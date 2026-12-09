import CmuxNextCompat
import CmuxNextWakeups

/// The sidebar's rows and selection passes, each observed and also run on
/// demand. The window swaps a workspace's content in on a switch's own turn
/// (or its observation hop); the bridge reached `SidebarModel` a hop later and
/// the view drew it a hop after that, so the first frame of a new workspace
/// (Cmd-N) showed its content beside the old row selected and no new row. The
/// window runs `syncNow` before the swap: rows, selection and the drawn list
/// land in the same turn. A switch to a listed workspace runs only the
/// selection pass, which the list draws as a patch of the old and new rows. The app's
/// SidebarBridge owns one.
///
/// Each pass has one observation and runs once for a change. `syncNow` runs in the turn of the change,
/// after the write that fired the pass's observation: its run is the tracked one, and it reads the new
/// values, so the pass's own hop finds nothing changed and computes nothing. Before, the hop of the same
/// change ran every pass a second time (for a space switch, a second walk of every row of the space and
/// a second fill of the rows feed, ahead of the commit that shows the switch).
@MainActor
public final class SidebarSameTurn {
    /// What one pass's observation tells its task: a value the pass read is about to change. Not main-actor
    /// isolated: the will-set callback marks it from inside the write.
    nonisolated private final class Change: Sendable {
        /// Set by the will-set callback (inside the write); cleared by the run that reads the new values.
        private let stale = Atomic<Bool>(true)
        let wakes: AsyncStream<Void>
        private let wake: AsyncStream<Void>.Continuation

        init() {
            let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            wakes = stream
            wake = continuation
            continuation.yield(()) // the pass's first run
        }

        /// A value the pass read is about to change: its task runs the pass after the write.
        func mark() {
            stale.store(true, ordering: .releasing)
            wake.yield(())
        }

        /// The run that starts now reads the values as they are.
        func clear() { stale.store(false, ordering: .releasing) }

        /// Whether a value changed since the last run (asked once: the next answer is false).
        func take() -> Bool { stale.exchange(false, ordering: .acquiringAndReleasing) }

        /// The pass's task decides again; nothing is marked changed.
        func again() { wake.yield(()) }

        func finish() { wake.finish() }
    }

    /// When a pass's observation hop may run it again: at most once a frame, and never more than half the main thread.
    /// A run that cost `cost` runs again `max(frame, cost)` after it ended (a `DemandTimer`, no polling), so a pass that walks every machine's workspaces
    /// (176 machines: the rows pass, Leo's NIGHTLY 2026-11-29, "everything is lagging to absolute bits") can no
    /// longer run back to back on every turn a watch drains its lines; the changes of that wait land in one run. A run
    /// under `cheap` waits for nothing (each change still draws in its own hop), and `syncNow` (a switch's own turn)
    /// never waits: it is the same-turn path.
    struct Pacing {
        static let frame = Duration.microseconds(16_667), cheap = Duration.milliseconds(1)
        private var ended: ContinuousClock.Instant?
        private var cost: Duration = .zero

        /// How long the hop waits before it runs the pass, as of `now`; nil: run now.
        func delay(now: ContinuousClock.Instant = .now) -> Duration? {
            guard let ended, cost >= Self.cheap else { return nil }
            let due = ended + max(Self.frame, cost)
            return due > now ? due - now : nil
        }

        /// Notes a run of the pass from `start` to `end`.
        mutating func ran(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant = .now) {
            (ended, cost) = (end, end - start)
        }
    }

    private let view: SidebarView
    private var passes: [(listsRows: Bool, run: @MainActor () -> Void)] = []
    private var changes: [Change] = []
    private var tasks: [Task<Void, Never>] = []
    /// Each pass's ``Pacing`` and the timer of its paced run, by pass.
    private var pacings: [Pacing] = []
    private var timers: [DemandTimer] = []
    /// True from an `observe` with `showsFirstRunAtOnce` to the first run of that pass.
    private var showsNextRunAtOnce = false
    /// True from that first run to the show that the run's caller makes after it, in the same turn (`showOwed`).
    private var owesShow = false

    /// The rows passes, for a list that holds them under its drag (`SidebarModel.heldRowsPass`): `runIfDue` runs the
    /// pass when a change waits for it (true: it ran); `wake` lets its hop decide again.
    private var rowsPasses: [(runIfDue: @MainActor () -> Bool, wake: @MainActor () -> Void)] = []

    public init(view: SidebarView) {
        self.view = view
        view.model.heldRowsPass = (runNow: { [weak self] in self?.runHeldRows() }, wake: { [weak self] in self?.wakeRows() })
    }

    /// Whether the rows pass waits now: a list of this sidebar holds a drag under which a change nobody asked for
    /// waits until the release (`SidebarListView.holdsRowsPass`), and the store still lists what the drag carries
    /// (`storeListsCarried`). The pass names every listed workspace's row on the main thread, in a frame of the carry,
    /// for a change the list keeps back: it runs once, at the release (`runHeldRows`). The list notes that a pass
    /// waits under its drag: the drag's next look lets it run once the drag holds no change (`rowsPassFollowsLook`).
    /// `syncNow` (the window's own turn: a switch, a new workspace) never waits.
    private func waitsUnderDrag(_ watch: SingleArmedTracking, _ lists: (@MainActor @Sendable ([WorkspaceID]) -> Bool)?,
                                wake: @escaping @Sendable () -> Void) -> Bool {
        guard let list = view.model.draggingList, list.holdsRowsPass, storeListsCarried(watch, lists, wake: wake) else { return false }
        list.heldDrag.passWaits = true
        return true
    }

    /// A held drag's release, before its drop is read: runs each rows pass a change waits for and draws the model in
    /// this turn, so the list takes the change as one that landed in the carry (`SidebarListView.runHeldRowsPass`).
    private func runHeldRows() {
        guard rowsPasses.map({ $0.runIfDue() }).contains(true) else { return }
        view.renderNow()
        showOwed()
    }

    /// The rows passes' hops decide again: a drag lifted or ended, or the user asked for something.
    private func wakeRows() { for pass in rowsPasses { pass.wake() } }

    /// Whether the store still lists every workspace the held drag carries, by `lists`' lookups by id alone (never the
    /// pass). Tracked, one registration a drag: a change of what the lookups read (a store's list of workspaces) asks
    /// again (`wake`). True with nothing to ask: a group's or an item's drag, or a pass that gave no lookup.
    private func storeListsCarried(_ watch: SingleArmedTracking, _ lists: (@MainActor @Sendable ([WorkspaceID]) -> Bool)?,
                                   wake: @escaping @Sendable () -> Void) -> Bool {
        guard let lists, let drag = view.model.draggingList?.drag, case let .workspaces(ids) = drag.payload else { return true }
        return watch.track(shape: [ObjectIdentifier(drag)], { lists(ids) }, onChange: wake)
    }

    /// Observes `compute`, handing each value to `apply`; `syncNow` runs it too. `listsRows`
    /// marks the rows pass, which walks every workspace. `showsFirstRunAtOnce` is the bridge's word for the
    /// rows pass of a window with no saved spaces, whose seed wrote the window's space from the store: the
    /// first run of that pass is part of the window's making, so the view shows its rows in that turn, one
    /// time (`SidebarView.showRowsOfTheMaking`). That run uses the word up also when
    /// it changes no row; each later run draws as before. The run draws nothing itself: it records that the
    /// show is owed, and its caller makes the show after it (`showOwed`). `storeLists`, for the rows pass: whether
    /// the store lists each of these workspaces, asked by id when the pass begins to wait under a held drag that
    /// carries them and at each change of what the answer read; one that is gone runs the pass at once (its change
    /// ends the drag).
    public func observe<Value: Sendable>(listsRows: Bool = false, showsFirstRunAtOnce: Bool = false,
                                  storeLists: (@MainActor @Sendable ([WorkspaceID]) -> Bool)? = nil,
                                  _ compute: @escaping @MainActor @Sendable () -> Value,
                                  apply: @escaping @MainActor @Sendable (Value) -> Void,
                                  fileID: StaticString = #fileID, line: UInt = #line) {
        // One registration armed at a time: a run while it has not fired reads what the last run read, untracked.
        let tracking = SingleArmedTracking(), change = Change(), index = pacings.count, timer = DemandTimer(owner: "SidebarSameTurn.pace")
        let carried = SingleArmedTracking() // the store's word on a held drag's workspaces (`storeListsCarried`)
        if showsFirstRunAtOnce { showsNextRunAtOnce = true }
        pacings.append(Pacing())
        timers.append(timer)
        let run: @MainActor @Sendable () -> Void = { [weak self] in
            change.clear()
            let start = ContinuousClock.now
            // Every run applies: `apply` compares with what it applied.
            apply(tracking.track(shape: [], { compute() }, onChange: { change.mark() }, fileID: fileID, line: line))
            self?.pacings[index].ran(from: start)
            guard showsFirstRunAtOnce, let self, self.showsNextRunAtOnce else { return }
            self.showsNextRunAtOnce = false
            self.owesShow = true
        }
        passes.append((listsRows, run))
        changes.append(change)
        if listsRows {
            rowsPasses.append((runIfDue: {
                guard change.take() else { return false }
                run()
                return true
            }, wake: { change.again() }))
        }
        // task-owner: the pass's runs after a change; ends with `cancel()` (the bridge's teardown)
        tasks.append(Task { [weak self] in
            for await _ in change.wakes {
                // The rows pass under a held drag that holds changes: the change stays marked and the release runs the
                // pass. A carried workspace the store no longer lists runs it now: its change ends the drag, as before.
                if listsRows, self?.waitsUnderDrag(carried, storeLists, wake: { change.again() }) == true { continue }
                // An expensive pass that ran within its frame runs again when the frame is over, once for every change
                // that came meanwhile (the timer is armed once; a run before it fires leaves it nothing to take).
                if let delay = self?.pacings[index].delay() {
                    if !timer.isScheduled {
                        timer.schedule(after: delay) { @MainActor [weak self] in
                            // A drag lifted meanwhile: its release runs the pass.
                            if listsRows, self?.waitsUnderDrag(carried, storeLists, wake: { change.again() }) == true { return }
                            if change.take() { run() }
                            self?.showOwed()
                        }
                    }
                    continue
                }
                // A run since the change (`syncNow`, in the turn of the change) read the new values already.
                if change.take() { run() }
                self?.showOwed() // the show of the pass's first run, directly after that run; no other run owes one
            }
        })
    }

    /// Runs the passes in order (rows, then selection) and draws the sidebar now. `rows` false
    /// skips the rows pass: a workspace shown before is listed already, and a switch to it
    /// should not pay a walk of every workspace.
    public func syncNow(rows: Bool) {
        for pass in passes where rows || !pass.listsRows { pass.run() }
        view.renderNow()
        showOwed()
    }

    /// Makes the show that the first run of the rows pass owes. The run's caller calls it with no suspension
    /// after the run. In `syncNow` the run is in front of the selection pass: a show inside the run drew the
    /// list without the selection, and `syncNow` then drew it one more time for the selection. After the draw
    /// of `syncNow` the show's own draw finds nothing new, and only its release of a change that the list kept
    /// back under the pointer is left.
    private func showOwed() {
        guard owesShow else { return }
        owesShow = false
        view.showRowsOfTheMaking()
    }

    /// Whether the sidebar still lists another space than `space`, the window's: the space changed in this
    /// turn (a space switch, or a workspace of another space shown by id), so the rows pass must run with the
    /// content swap. A workspace the window kept mounted ran no rows pass and drew beside the old space's rows.
    public func listsAnotherSpace(than space: String) -> Bool {
        view.model.activeProfileID.map { $0.rawValue != space } ?? false
    }

    /// Runs `show`, the window's content swap for a space switch, then the rows pass if the sidebar still lists
    /// another space than `space`: a switch that swaps no content (an empty space waits for its first workspace,
    /// a page or a waiting machine keeps what is shown) ran no pass, and the sidebar listed the space the window
    /// left until an observation hop. A swap that ran the pass leaves nothing to do here.
    public func showing(space: @autoclosure () -> String, _ show: () -> Void) {
        show()
        if listsAnotherSpace(than: space()) { syncNow(rows: true) }
    }

    public func cancel() {
        view.model.heldRowsPass = nil
        for task in tasks { task.cancel() }
        for timer in timers { timer.cancel() }
        for change in changes { change.finish() }
    }
}
