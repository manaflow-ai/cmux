public import CmuxNextWakeups

/// When the New Tab spare pool (CmuxNextApp's `NewTabSparePool`) works on its parked pages: the fit to the pane a
/// Cmd-T fills, their covers, the split prefetch. Every such piece lays out or shows a page nobody sees (a Chromium
/// page unhides its view and child window for it: 50 to 170 ms of main thread in a loaded app, scroll lane of
/// 2026-12-08), so none of it runs in the turn of what a person does, nor in the frames after it:
///
/// - a request does nothing in its caller's turn. It only notes the work under its key (a later request with the same
///   key replaces it: fifty tab opens leave one fit) and waits;
/// - work runs once the app rested: `quiet` after the last request that came from an action
///   (``schedule(_:pushingBack:_:)``), and only while `held` is false (the pool's: input rested as long, no open in
///   flight, no layout motion). A request during the wait does not reset the timer: the deadline that finds a later
///   request waits only the rest of its `quiet`, and one that finds the app busy waits `quiet` again. It never asks
///   every frame;
/// - one piece of work per turn, each as one background task on the app's scheduler (it yields to the frame's budget
///   and to pending input). Work a turn leaves for later (the next split size, the fit back) runs in a following turn
///   while the app stays at rest, and waits again as soon as an action or input comes.
///
/// So the cost of parked pages per action is bounded by the pieces (keys), not by how many actions came before.
///
/// ```swift
/// let work = AgentPaneParkedWork(on: mainWork, quiet: { .milliseconds(750) }, held: { input.inputUnderWay })
/// work.schedule("fit") { pool.fitParked() }
/// ```
@MainActor
public final class AgentPaneParkedWork {
    /// What the turns did since this was made (always counted: tests and `debug.new_tab` read them).
    public struct Counts: Equatable, Sendable {
        /// Requests (``AgentPaneParkedWork/schedule(_:pushingBack:_:)`` calls).
        public var requests = 0
        /// Turns that ran one piece of work.
        public var turns = 0
        /// Due turns that found the app busy (an action since the wait began, or `held`) and waited again.
        public var waits = 0

        public init() {}
    }

    public private(set) var counts = Counts()

    private let queue: FrameBatchQueue
    private let timer: DemandTimer
    private let quiet: @MainActor () -> Duration
    private let held: @MainActor () -> Bool
    /// The time on the wait's clock, from when this was made.
    private let elapsed: @MainActor () -> Duration
    /// When the last request that came from an action was made (``elapsed``).
    private var acted = Duration.zero
    private var pending: [(key: String, work: @MainActor () -> Void)] = []
    /// Bumped by each request that came from an action: a wait or a run that began before it starts over.
    private var activity = 0
    /// The ``activity`` a waiting deadline was set at; nil while none waits.
    private var armed: Int?
    /// The ``activity`` the turns in flight began at; nil while no turn is queued.
    private var running: Int?
    /// The ``activity`` at the last turn that ran: work it left for later goes on without a new wait.
    private var rested: Int?

    /// - Parameters:
    ///   - owner: The turns' name in the watchdog's records and `debug.wakeups` (the pool's `NewTabSparePool.fit`).
    ///   - work: The app's main-thread scheduler; each turn is one background task on it.
    ///   - clock: The wait's clock (tests pass their own).
    ///   - quiet: How long the app rests before a turn (read at each wait: tests shorten it).
    ///   - held: Whether the app is busy now (the pool: input not rested, an open in flight, a layout motion).
    public init(owner: String = "NewTabSparePool.fit", on work: MainWorkScheduler, clock: any Clock<Duration> = ContinuousClock(),
                quiet: @escaping @MainActor () -> Duration, held: @escaping @MainActor () -> Bool = { false }) {
        queue = FrameBatchQueue(owner: owner, budgeted: .background, on: work)
        timer = DemandTimer(owner: owner + ".rest", clock: clock)
        self.quiet = quiet
        self.held = held
        elapsed = Self.elapsed(on: clock)
    }

    /// The time on `clock` since this call.
    private static func elapsed<C: Clock<Duration>>(on clock: C) -> @MainActor () -> Duration {
        let start = clock.now
        return { start.duration(to: clock.now) }
    }

    /// Whether work waits for its turn.
    public var isPending: Bool { !pending.isEmpty }

    /// Whether `key` waits for its turn.
    public func waits(for key: String) -> Bool { pending.contains { $0.key == key } }

    /// Notes `work` under `key` for a turn at rest; nothing runs in the caller's turn. `pushingBack`: the request comes
    /// from something a person (or a script in their place) did, so the rest starts over; false for the pool's own
    /// follow-up work and for content changes, which must not keep the pool waiting for ever while chats stream.
    public func schedule(_ key: String, pushingBack: Bool = true, _ work: @escaping @MainActor () -> Void) {
        counts.requests += 1
        if let index = pending.firstIndex(where: { $0.key == key }) { pending[index].work = work } else { pending.append((key, work)) }
        if pushingBack {
            activity &+= 1
            acted = elapsed()
        }
        guard armed == nil, running == nil else { return } // the wait or the turn in flight sees it
        // Follow-up work of a turn that just ran, with nothing done since: the app is still at rest.
        if !pushingBack, rested == activity, !held() { return enqueue() }
        arm()
    }

    /// Drops the work waiting under `key`.
    public func cancel(_ key: String) {
        pending.removeAll { $0.key == key }
        if pending.isEmpty { disarm() }
    }

    /// Drops all waiting work (the pool dropped its pages).
    public func cancelAll() {
        pending.removeAll()
        disarm()
    }

    private func disarm() {
        if armed != nil { timer.cancel() }
        armed = nil
    }

    /// Waits `wait` (nil: the whole `quiet`), then looks.
    private func arm(_ wait: Duration? = nil) {
        guard armed == nil, running == nil, !pending.isEmpty else { return }
        armed = activity
        timer.schedule(after: wait ?? quiet()) { @MainActor [weak self] in self?.due() }
    }

    private func due() {
        guard let since = armed else { return }
        armed = nil
        guard !pending.isEmpty else { return }
        // An action since the wait began: the rest of its quiet. The app is busy: the whole quiet again.
        let left = quiet() - (elapsed() - acted)
        guard since == activity || left <= .zero, !held() else {
            counts.waits += 1
            return arm(since == activity || left <= .zero ? nil : left)
        }
        enqueue()
    }

    private func enqueue() {
        running = activity
        queue.enqueue { [weak self] in self?.turn() }
    }

    private func turn() {
        guard let since = running else { return }
        running = nil
        guard !pending.isEmpty else { return }
        // Input or an action came between the deadline and this frame: the rest starts over.
        guard since == activity, !held() else { counts.waits += 1; return arm() }
        let next = pending.removeFirst()
        counts.turns += 1
        rested = activity
        next.work()
        guard !pending.isEmpty, armed == nil, running == nil else { return }
        if rested == activity, !held() { enqueue() } else { arm() }
    }
}
