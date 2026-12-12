/// Main-actor work run on the display frame (architecture.md 2, plans/cmux-next/main-thread-budget.md):
/// the one batch primitive behind every frame batch (the daemon store drain, the control work
/// queue, sidebar row patches, content presentation).
///
/// The queue is a ``FrameClient`` of its scheduler, active only while work is queued, so an idle
/// app has no frame wakeups. Two kinds:
/// - A frame queue (``init(owner:scheduler:)``) runs all its work every frame, unbudgeted: work a
///   person's action caused (the content a tab switch shows, the page a new tab replaces) is never
///   held or moved to a later frame. Its work runs as plain calls, with no per-item bookkeeping; a frame queue on
///   the app's scheduler (``init(owner:frameOn:)``: the daemon store drain) runs each item as an unbudgeted
///   ``MainWorkClass/frame`` task of its owner, so the watchdog names it and its time is in the owner's record.
/// - A budgeted queue (``init(owner:budgeted:on:)``: agent and CLI requests) ticks on
///   the app's one ``MainWorkScheduler`` after the higher classes: its work one task at a time, in
///   order, while ``MainFrameBudget`` lets the class run (never while a motion hold or a person's
///   pending input withholds it), and keeps the rest for the next frame.
///
/// ```swift
/// let requests = FrameBatchQueue(owner: "Control.frames", budgeted: .automation, on: mainWork)
/// requests.enqueue { handle(request) }
/// ```
@MainActor
public final class FrameBatchQueue {
    /// Names the queue in the wakeup ledger, debug.wakeups, signposts and the watchdog's records.
    public let owner: String
    /// Its work's class: ``MainWorkClass/frame`` for a frame queue, else the budgeted class.
    public let workClass: MainWorkClass
    private let source: Source
    /// Queued work from ``head`` on (a run slot is cleared so its captures go at once); the
    /// array is compacted when it empties, or when the run prefix is most of it.
    private var pending: [(@MainActor () -> Void)?] = []
    private var head = 0
    /// Built in init (lazy because its callback captures self; no IUO).
    private lazy var client: FrameClient = {
        switch source {
        case .frame(let scheduler):
            FrameClient(owner: owner, isAnimation: false, on: scheduler) { [weak self] _ in self?.drainAll() ?? false }
        case .recordedFrame(let scheduler, let budget, let taskOwner):
            FrameClient(owner: owner, isAnimation: false, on: scheduler) { [weak self] _ in self?.drainAll(budget, taskOwner) ?? false }
        case .budgeted(let budgeted, let work, let taskOwner):
            FrameClient(owner: owner, budgeted: budgeted, on: work) { [weak self] _, budget in
                self?.drain(budget, budgeted.workClass, taskOwner) ?? false
            }
        }
    }()

    /// Where the queue's frames come from.
    private enum Source {
        case frame(FrameScheduler)
        /// The app scheduler's frames, its budget (each item a recorded frame task) and the queue's interned owner.
        case recordedFrame(FrameScheduler, MainFrameBudget, MainTaskOwner)
        /// The class, the app's scheduler, and the queue's owner interned on its board.
        case budgeted(BudgetedWorkClass, MainWorkScheduler, MainTaskOwner)
    }

    /// A queue of work a person's action caused: all of it every frame, unbudgeted.
    ///
    /// - Parameters:
    ///   - owner: The queue's name in the ledger and debug.wakeups.
    ///   - scheduler: The frame scheduler (default ``FrameScheduler/app``).
    public init(owner: String, scheduler: FrameScheduler = .app) {
        self.owner = owner
        workClass = .frame
        source = .frame(scheduler)
        _ = client
    }

    /// A queue of frame work on the app's ``MainWorkScheduler``: all of it every frame, unbudgeted, on its link
    /// (before the budgeted classes), each item run as a ``MainWorkClass/frame`` task of `owner` on its budget, so
    /// the stall watchdog names it and `debug.main_budget` records its time (main-thread-scheduling.md G4: the
    /// daemon store drain, owner `daemon.store.drain`).
    ///
    /// - Parameters:
    ///   - owner: The queue's name in the ledger, debug.wakeups and the budget's owner record (interned here, once).
    ///   - work: The app's one main-thread scheduler.
    public init(owner: String, frameOn work: MainWorkScheduler) {
        self.owner = owner
        workClass = .frame
        source = .recordedFrame(work.frames, work.budget, work.budget.board.owner(owner))
        _ = client
    }

    /// A queue of budgeted work on the app's ``MainWorkScheduler``.
    ///
    /// - Parameters:
    ///   - owner: The queue's name in the ledger and the watchdog's records (interned on the
    ///     budget's board here, once, so each task starts without a lock).
    ///   - budgeted: `visible` for screen updates no action of the person caused,
    ///     `automation` for work an agent, the CLI or another process asked for, `background` for
    ///     work nobody sees this frame.
    ///   - work: The app's one main-thread scheduler.
    public init(owner: String, budgeted: BudgetedWorkClass, on work: MainWorkScheduler) {
        self.owner = owner
        workClass = budgeted.workClass
        source = .budgeted(budgeted, work, work.budget.board.owner(owner))
        _ = client
    }

    /// Queues `work` for the next display frame (after work queued before it).
    public func enqueue(_ work: @escaping @MainActor () -> Void) {
        pending.append(work)
        client.activate()
    }

    /// Work queued and not run yet.
    public var count: Int { pending.count - head }

    /// Runs the work queued before this frame, from the front, while the class may run (checked
    /// before the first task too, so motion holds, pending input, and exhausted render budgets are
    /// never bypassed); the rest stays in place, ahead of work queued meanwhile, which waits for the
    /// next frame. No copy and no re-insert: a backlog of N costs O(N) over all its frames. True
    /// while work is left.
    private func drain(_ budget: MainFrameBudget, _ mainClass: MainWorkClass, _ taskOwner: MainTaskOwner) -> Bool {
        let end = pending.count
        var ran = 0
        while head < end {
            guard budget.mayRun(mainClass, recordIdle: ran > 0) else { break }
            let work = takeHead()
            budget.run(mainClass, owner: taskOwner) { work?() }
            ran += 1
        }
        compact()
        return head < pending.count
    }

    /// Runs everything queued before this frame (a frame queue); true while more arrived during it.
    private func drainAll() -> Bool {
        let end = pending.count
        while head < end { takeHead()?() }
        compact()
        return head < pending.count
    }

    /// Runs everything queued before this frame, each item a frame task of `taskOwner` on `budget`; true while more
    /// arrived during it.
    private func drainAll(_ budget: MainFrameBudget, _ taskOwner: MainTaskOwner) -> Bool {
        let end = pending.count
        while head < end {
            let work = takeHead()
            budget.run(.frame, owner: taskOwner) { work?() }
        }
        compact()
        return head < pending.count
    }

    /// The work at ``head``, its slot cleared.
    private func takeHead() -> (@MainActor () -> Void)? {
        let work = pending[head]
        pending[head] = nil
        head += 1
        return work
    }

    /// Drops the run prefix: all of it, keeping the buffer, once the queue is empty; otherwise
    /// once it is most of the array (amortized O(1) per item under a standing backlog).
    private func compact() {
        if head == pending.count {
            pending.removeAll(keepingCapacity: true)
            head = 0
        } else if head >= 64, head * 2 >= pending.count {
            pending.removeFirst(head)
            head = 0
        }
    }
}
