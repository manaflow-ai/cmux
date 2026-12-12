public import CmuxNextWakeups

/// Whether what a parked New Tab page draws (the chat list's first page and the picked model:
/// ``AgentPaneNewTabFrame/generation``) has rested, and for how long. The spare pool takes a parked page's pictures
/// by it (``AgentPaneParkedSpares``): a picture of content that changes again at once is dropped with the change, so
/// taking one per change bought nothing and cost a show and a hide of the page each time (while chats stream the list
/// changes more than once a second).
///
/// It is told when the content may have changed (``note()``) and looks at the generation only when its one timer
/// fires: a change during a wait starts the wait again, so it wakes once per ``settle`` while the content keeps
/// changing and not at all once it reached the long rest.
///
/// ```swift
/// let rest = AgentPaneContentRest { frames.generation }
/// rest.onRest = { level in if level == .long { takeSplitFrames() } else { takeCover() } }
/// rest.note() // a chat list answer came
/// ```
@MainActor
public final class AgentPaneContentRest {
    /// How long the content has been the same.
    public enum Level: Int, Comparable, Sendable {
        /// It changed less than ``AgentPaneContentRest/settle`` ago, or nobody asked yet.
        case none
        /// The same for ``AgentPaneContentRest/settle``: worth a cover.
        case short
        /// The same for ``AgentPaneContentRest/long``: worth the split frames too (two more renders of the page).
        case long

        public static func < (lhs: Level, rhs: Level) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    /// The short rest (tests shorten it).
    public var settle: Duration = .seconds(1)
    /// The long rest, from the last change (tests shorten it).
    public var long: Duration = .seconds(4)
    /// The rest of the content seen last.
    public private(set) var level = Level.none
    /// Called at each level the content reaches.
    public var onRest: (@MainActor (Level) -> Void)?

    private let timer: DemandTimer
    private let generation: @MainActor () -> UInt64
    private var seen: UInt64?

    /// - Parameters:
    ///   - clock: The waits' clock (tests pass their own).
    ///   - generation: The content's generation now.
    public init(clock: any Clock<Duration> = ContinuousClock(), generation: @escaping @MainActor () -> UInt64) {
        timer = DemandTimer(owner: "NewTabSparePool.content", clock: clock)
        self.generation = generation
    }

    /// The content may have changed, or someone waits for its rest: reads it, and starts a wait when none runs and the
    /// long rest is not reached.
    public func note() {
        let now = generation()
        if seen != now { seen = now; level = .none }
        guard level != .long else { return }
        let next: Level = level == .none ? .short : .long
        let wait = next == .short ? settle : max(.zero, long - settle)
        timer.scheduleIfIdle(after: wait) { @MainActor [weak self] in self?.due(now, next) }
    }

    /// Forgets the content seen and ends the wait (the pool dropped its pages).
    public func reset() {
        timer.cancel()
        seen = nil
        level = .none
    }

    private func due(_ armed: UInt64, _ next: Level) {
        // It changed during the wait: that wait proved nothing, the next one starts now.
        guard generation() == armed, seen == armed else { return note() }
        level = next
        onRest?(next)
        note()
    }
}
