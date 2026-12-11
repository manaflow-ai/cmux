public import CmuxNextWakeups

/// When the New Tab spare pool (CmuxNextApp's `NewTabSparePool`) closes the pages it holds over its capacity: the
/// closed New Tab pages it took back (``AgentPaneSpareSlot/returned(_:)``).
///
/// A closed untouched New Tab page used to come back only while the pool was empty. With the pool's one page parked,
/// which is the usual state a second after a Cmd-T, the closed page was refused ("slot full") and torn down 500 ms
/// after the close, whatever the person did next: its page window's close and dealloc (113 and 161 ms of main thread
/// in a loaded app, hitches-2212) landed in the next Cmd-W or Cmd-T, and that Cmd-T then found a pool whose own page
/// was made a second ago and had not painted. Now the page comes back and waits here:
///
/// - nothing is closed in a close's own turn, nor a fixed time after it;
/// - the pages over capacity stay ``keep`` after the last one came back, so a person who opens and closes tabs gets
///   the same pages again and the pool makes none;
/// - then they are closed one per turn at rest (`AgentPaneParkedWork`: the person's input rested, no open in flight,
///   no layout motion), each in a turn of its own.
///
/// Memory pressure and the pool's own drop close every page at once, as before (`NewTabSparePool.dropAll`).
///
/// ```swift
/// let surplus = AgentPaneSpareSurplus(on: parked.work) { pool.closeOneOverCapacity() }
/// surplus.returned() // a closed page came back
/// ```
@MainActor
public final class AgentPaneSpareSurplus {
    /// How long the pages over capacity stay after the last one came back (tests shorten it). The closed chats the
    /// retirer keeps for Reopen Closed stay as long (`AgentPageRetirer`, `ClosedPageKeeper`).
    public var keep: Duration = .seconds(30)
    /// Pages closed since this was made (tests and `debug.new_tab` read it).
    public private(set) var retired = 0

    private let timer: DemandTimer
    private let work: AgentPaneParkedWork
    private let retire: @MainActor () -> Bool

    /// - Parameters:
    ///   - work: The pool's turns at rest; a retire is one piece of work there, under its own key.
    ///   - clock: The clock of ``keep`` (tests pass their own).
    ///   - retire: Closes one page over the pool's capacity; false when none is over it.
    public init(on work: AgentPaneParkedWork, clock: any Clock<Duration> = ContinuousClock(), retire: @escaping @MainActor () -> Bool) {
        self.work = work
        self.retire = retire
        timer = DemandTimer(owner: "NewTabSparePool.surplus", clock: clock)
    }

    /// Whether pages over capacity wait for the end of their ``keep`` or for their turn.
    public var isPending: Bool { timer.isScheduled || work.waits(for: Self.key) }

    /// A closed page came back: the pages over capacity stay ``keep`` from now. Nothing is closed here.
    public func returned() {
        work.cancel(Self.key)
        // wakeup-allow: once per closed New Tab page that came back, ``keep`` later; none while no page came back.
        timer.schedule(after: keep) { @MainActor [weak self] in self?.ask() }
    }

    /// The pool dropped its pages: nothing is left to close.
    public func cancel() {
        timer.cancel()
        work.cancel(Self.key)
    }

    private static let key = "retire"

    /// One page is closed in the next turn at rest, and the one after it in a turn of its own. The request does not
    /// push the rest back: it comes from no action.
    private func ask() {
        work.schedule(Self.key, pushingBack: false) { [weak self] in
            guard let self, retire() else { return }
            retired += 1
            ask()
        }
    }
}
