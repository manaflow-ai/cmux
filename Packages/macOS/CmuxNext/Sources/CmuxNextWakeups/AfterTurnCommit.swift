/// Runs main-actor work once, after the commit of the turn that asked for it (``AfterFrameCommit``), or at a deadline
/// when the run loop commits nothing first (a window that shows nothing, a run loop that never waits). For work a turn
/// asks for that must not hold that turn's frame: a save of every window's records after a Cmd-N, which builds them on
/// the main actor. A second ``wait(_:)`` while one waits replaces its work; ``cancel()`` drops it.
///
/// ```swift
/// let afterTurn = AfterTurnCommit(owner: "WindowRecordSaver.afterTurn", deadline: .milliseconds(100))
/// afterTurn.wait { [weak self] in self?.startSave() }
/// ```
public import CmuxNextCompat
@MainActor
public final class AfterTurnCommit {
    private let deadline: Duration
    private let timer: DemandTimer
    /// Counts each wait, so a commit or deadline of an earlier one runs nothing.
    private var generation = 0
    private var work: (@MainActor () -> Void)?

    /// - Parameters:
    ///   - owner: the deadline's name in the wakeup ledger.
    ///   - deadline: how long the work waits for a commit at most.
    public init(owner: String, deadline: Duration) {
        self.deadline = deadline
        timer = DemandTimer(owner: owner)
    }

    /// Whether work waits for its turn's commit now.
    public var isWaiting: Bool { work != nil }

    /// Runs `work` after this turn's commit, or at the deadline, whichever comes first; once.
    public func wait(_ work: @escaping @MainActor () -> Void) {
        generation &+= 1
        let generation = generation
        self.work = work
        AfterFrameCommit().run { [weak self] in self?.run(generation) }
        timer.schedule(after: deadline) { @MainActor [weak self] in self?.run(generation) }
    }

    /// Drops the waiting work, if any.
    public func cancel() {
        work = nil
        timer.cancel()
    }

    private func run(_ generation: Int) {
        guard generation == self.generation, let work else { return }
        cancel()
        work()
    }
}
