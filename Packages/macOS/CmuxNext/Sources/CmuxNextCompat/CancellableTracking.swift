public import Observation

/// One `withObservationTracking` registration that its owner can end before it fires.
///
/// Before macOS 27 the public API has no cancel: a registration stays in the registrar of every value its tracked
/// closure read until one of those values changes. An owner that arms a new tracking in place of one that has not fired
/// (a memo re-keyed, a re-arm over a new shape, a stream that ended, a workspace closed) left the old one there for
/// good when its values never changed again: each repetition added one registration and its `onChange` closure to
/// every registrar it read, and the registrars' dictionaries only grew (a bench app at 19.8 GB virtual crashed in
/// `ObservationRegistrar.Context.registerTracking` growing one).
///
/// The tracked closure also reads this registration's own trigger. ``cancel()`` writes the trigger: that write is a
/// change the tracking observes, so the Observation runtime runs its change callback and, as for any change, removes
/// the whole tracking from every registrar it was in. The callback sees the registration cancelled and does not run
/// the owner's `onChange`. A registration that already fired ignores `cancel()`.
///
/// ```swift
/// registration?.cancel()                       // the old one, fired or not
/// let (value, next) = CancellableTracking.track { build() } onChange: { markStale() }
/// registration = next
/// ```
public nonisolated final class CancellableTracking: Sendable {
    /// Set once: by the first change (the owner's `onChange` ran) or by ``cancel()`` (it never will).
    private let ended = Atomic<Bool>(false)
    private let trigger = Trigger()

    /// The counter of the task that armed this registration (``Count``), nil in the app.
    private let count: Count?

    private init() {
        count = Count.current
        count?.adjust(1)
    }

    deinit { count?.adjust(-1) }

    /// Registrations alive (held by the Observation runtime or by their owner) that were armed by tasks this counter is
    /// set for, as ``ObservationWork`` counts visits: a test sets one around the owner's start; a repeated arm and
    /// cancel must leave it flat. With no counter set (the app), arming reads one task local and nothing else.
    public nonisolated final class Count: Sendable {
        @TaskLocal public static var current: Count?
        private let alive = Mutex(0)
        public init() {}
        /// Registrations armed under this counter that are still alive.
        public var live: Int { alive.withLock { $0 } }
        fileprivate func adjust(_ delta: Int) { alive.withLock { $0 += delta } }
    }

    /// `apply`, tracked: `onChange` runs once, synchronously inside the first mutation of a value `apply` read (as
    /// `withObservationTracking`'s does), unless ``cancel()`` came first.
    public static func track<T>(_ apply: () -> T, onChange: @escaping @Sendable () -> Void) -> (value: T, registration: CancellableTracking) {
        let registration = CancellableTracking()
        // The closure holds the registration (and its trigger) for as long as the runtime holds the closure: a
        // registration the owner dropped still ends by ``cancel()`` or by its first change, never earlier.
        // observation-allow: this is the cancellable wrapper; every arming goes through it.
        let value = withObservationTracking({
            registration.trigger.observe()
            return apply()
        }, onChange: { [registration] in // onchange-allow: forwards once to the owner's callback, which follows the rule at its site
            guard !registration.ended.exchange(true, ordering: .acquiringAndReleasing) else { return }
            onChange()
        })
        return (value, registration)
    }

    /// Whether the registration ended (it fired or was cancelled).
    public var isEnded: Bool { ended.load(ordering: .acquiring) }

    /// Ends the registration now if it has not fired: removes it from every registrar it was in, and its `onChange`
    /// never runs. Callable from any thread.
    public func cancel() {
        guard !ended.exchange(true, ordering: .acquiringAndReleasing) else { return }
        trigger.fire()
    }

    /// This registration, cancelled when the returned holder is released: an owner (a view, a loop) keeps the holder in a
    /// stored property, and its end ends the registration with no `deinit` of its own (a main-actor owner's `deinit` is
    /// nonisolated).
    public var held: Held { Held(self) }

    /// Holds a registration and cancels it on release (``held``).
    public nonisolated final class Held: Sendable {
        public let registration: CancellableTracking
        fileprivate init(_ registration: CancellableTracking) { self.registration = registration }
        deinit { registration.cancel() }
    }

    /// The one value only this registration's tracking reads.
    private nonisolated final class Trigger: Observable, Sendable {
        private let registrar = ObservationRegistrar()

        /// Read inside the tracked closure: the tracking observes it.
        var tick: Int {
            registrar.access(self, keyPath: \.tick)
            return 0
        }

        func observe() { _ = tick }

        /// A change of ``tick``: the tracking that read it is removed from every registrar.
        func fire() { registrar.withMutation(of: self, keyPath: \.tick) {} }
    }
}
