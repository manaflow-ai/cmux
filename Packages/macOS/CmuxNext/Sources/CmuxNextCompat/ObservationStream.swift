#if canImport(Darwin)
internal import Darwin
#else
internal import Glibc
#endif
internal import Observation
#if canImport(os)
internal import os
#endif

/// The values of a main-actor expression over time, with the call shape of
/// the Observation module's `Observations` sequence (macOS 26), so that
/// cmux-next runs on macOS 14 (plans/cmux-next/macos-floor.md, cx-s6wi.4).
///
///     for await scale in ObservationStream({ DesignSettings.shared.uiScale }) { ... }
///
/// On macOS 26 and later every iterator forwards to the system `Observations`,
/// so the main population runs Apple's code. On macOS 14 and 15 the iterator
/// below reimplements the same algorithm over `withObservationTracking`
/// (macOS 14), with the same steps in the same order:
///
/// 1. The first `next()` evaluates `emit` on the main actor inside
///    `withObservationTracking` and returns that value at once.
/// 2. Each later `next()` waits for the tracking's `onChange` (a will-set,
///    sent once per tracking), then hops to the main actor, evaluates `emit`
///    again with fresh tracking, and returns that value. The hop queues
///    behind the job that made the change, so the value is the one after the
///    whole main-actor transaction: several changes in one transaction, or
///    while the consumer is busy between two `next()` calls, give one value
///    (the latest), never one value per change.
/// 3. A change that arrives while the consumer is not waiting marks the
///    state dirty, and the next `next()` evaluates at once (no lost update).
/// 4. Cancellation of the iterating task resumes a waiting `next()`, which
///    then returns nil; a cancelled task always gets nil.
///
/// On both paths each evaluation of `emit` (the first value, every
/// re-evaluation, a primed `current(_:)` value) runs as one task of the app's
/// main-thread scheduler (``ObservationSite/evaluations``, installed at the
/// composition root): a visible task owned by the stream's site
/// (`#fileID:#line`), so the stall watchdog names it and its time is charged
/// to the frame (plans/cmux-next/main-thread-scheduling.md, G1). The hop to
/// the main actor stays where it is (inside Apple's `Observations` on the
/// system path), so this adds no delay and keeps one re-evaluation per burst.
///
/// Unlike the system type, a stream whose `Element` is `Equatable` emits
/// only values that differ from the last one it emitted (perf-speed-of-light.md
/// I1): a re-evaluation that gives an equal value wakes no consumer. The
/// `==` comes from the call site for an element with a nonisolated `Equatable` conformance (the
/// `Element: Equatable` initializers); for any other element the check is made once per iterator,
/// when its second value comes (`Element.self is any Equatable.Type`, a run-time lookup that is not
/// needed for the first value, which every stream started at launch emits), so it holds for every Equatable element, Optional and collections of
/// Equatable values included, on both paths. A stream of a non-Equatable
/// element (`Void`, tuples, classes) emits every re-evaluation: a consumer
/// that needs a wakeup for a change its value does not show returns `Void`
/// (`{ _ = model.a; _ = model.b }`), never an equal value. It never
/// polls or uses a timer: the only wakeups are the will-set callback, the
/// continuation resume and the main-actor hop, one each per change burst,
/// the same as the system type. Neither path writes to the WakeupLedger, so
/// debug.wakeups counts the same on both.
///
/// Differences from the system type:
/// - `emit` must be main-actor isolated. The system type takes any isolation
///   (`@isolated(any)`); calling such a closure synchronously inside
///   `withObservationTracking` needs a conversion that Swift 6 flags as a
///   future error, so this type takes the isolation that every call site
///   uses. A call site on another actor does not compile; it uses the system
///   `Observations` under `#available(macOS 26, *)`.
/// - No throwing form and no `untilFinished`: no call site needs them.
/// - Deallocation: on macOS 26 the system type wakes once more when an
///   object that `emit` read is deallocated (for example `{ [weak model] in
///   model?.value }` then yields nil). `withObservationTracking` on 14 and 15
///   has no deinit callback, so the fallback does not wake: a loop that waits
///   for that nil to end stays suspended until its task is cancelled. Every
///   owner must cancel its observation task when it goes away (audited
///   2026-10-10: the weak-capture call sites are app-lifetime services or
///   owners that cancel in deinit or teardown). The DEBUG override cannot
///   show this difference, because macOS 26 has the newer registrar.
/// - When the iterator ends or is dropped while a tracking is armed, that
///   tracking stays registered until the next change of a value it read,
///   which then fires into a finished state and does nothing.
/// - Observed values must change on the main actor. A will-set from another
///   thread can reach the main-actor re-evaluation before the new value is
///   stored; the value then comes one change late.
/// - One iterator serves one consumer. Calling `next()` from two tasks at
///   once on copies of one iterator is a programming error (the system type
///   traps); here the second waiter replaces the first.
public struct ObservationStream<Element: Sendable>: AsyncSequence, Sendable {
    public typealias Failure = Never

    private let emit: @MainActor @Sendable () -> Element
    /// Where the stream was made (`#fileID:#line`): ``ObservationWakes`` names the observers a change woke by it.
    let site: ObservationSite
    /// Set by `current(_:)`: the tracking armed by the evaluation it returned, and that value.
    private let primed: Primed?
    /// `==` of an `Equatable` element, known where the stream is made (the `Element: Equatable` initializers);
    /// nil: looked up at run time when iteration starts (`equality()`).
    let knownEquality: (@Sendable (Element, Element) -> Bool)?

    fileprivate struct Primed: Sendable {
        let state: ChangeState
        let value: Element
        /// The primed tracking serves one iterator; a later one starts unprimed.
        let once = OneShot()
    }

    fileprivate final class OneShot: Sendable {
        private let taken = Mutex(false)
        /// True the first time only.
        func take() -> Bool { taken.withLock { taken in defer { taken = true }; return !taken } }
    }

    /// Makes a sequence of the values of `emit`. `emit` runs on the main actor
    /// once when iteration starts and once after each change of an observable
    /// value that it read. Disfavored: an `Equatable` element takes the initializer that knows its `==`
    /// (without it Swift picked this one for every call site, ObservationStreamEqualityTests).
    @_disfavoredOverload
    public init(_ emit: @escaping @MainActor @Sendable () -> Element, fileID: StaticString = #fileID, line: UInt = #line) {
        self.emit = emit
        site = ObservationSite(fileID: fileID, line: line)
        primed = nil
        knownEquality = nil
    }

    fileprivate init(_ emit: @escaping @MainActor @Sendable () -> Element, site: ObservationSite, primed: Primed?,
                     knownEquality: (@Sendable (Element, Element) -> Bool)?) {
        self.emit = emit
        self.site = site
        self.primed = primed
        self.knownEquality = knownEquality
    }

    /// Evaluates `emit` now, on the main actor, with tracking, and returns that value with the
    /// stream of the later values: its first `next()` waits for a change of what this evaluation
    /// read. For a consumer that applies the first value in its own turn (the first frame), so
    /// the value is computed once, not again by the stream's first `next()`. The first iterator
    /// gets the primed tracking; another starts as a plain stream. Always the
    /// `withObservationTracking` path (also with the native opt-in).
    @MainActor @_disfavoredOverload
    public static func current(_ emit: @escaping @MainActor @Sendable () -> Element, fileID: StaticString = #fileID,
                               line: UInt = #line) -> (value: Element, later: ObservationStream) {
        primedStream(emit, site: ObservationSite(fileID: fileID, line: line), knownEquality: nil)
    }

    /// Evaluates `emit` now with tracking and returns that value with the stream primed on that tracking.
    @MainActor
    fileprivate static func primedStream(_ emit: @escaping @MainActor @Sendable () -> Element, site: ObservationSite,
                                         knownEquality: (@Sendable (Element, Element) -> Bool)?) -> (value: Element, later: ObservationStream) {
        let state = ChangeState(site: site)
        let value = LegacyIterator.track(emit, state: state)
        return (value, ObservationStream(emit, site: site, primed: Primed(state: state, value: value), knownEquality: knownEquality))
    }

    /// The tracking and the first value for ``Iterator``: the primed ones (`current(_:)`) for the first iterator.
    fileprivate func primedForIterator() -> Primed? {
        guard let primed, primed.once.take() else { return nil }
        return primed
    }

    public func makeAsyncIterator() -> Iterator {
        // The first value needs no ==: an element's run-time lookup waits for a second one (REOPEN-F7).
        let equality = knownEquality.map(Equality.known) ?? Equality.unresolved
        if let primed = primedForIterator() {
            return Iterator(legacy: LegacyIterator(emit: emit, state: primed.state), equality: equality, last: primed.value)
        }
        // The system-iterator path (NativeIterator) traps at launch on macOS 27
        // (exit 133); every OS uses the withObservationTracking path until it is fixed.
        if #available(macOS 26, *), ObservationStreamNativeOptIn.enabled {
            return Iterator(native: NativeIterator(emit, site: site), equality: equality)
        }
        return Iterator(legacy: LegacyIterator(emit: emit, site: site), equality: equality)
    }

    /// How an iterator compares a re-evaluation with the value it emitted last.
    enum Equality {
        /// `==` from the call site (an element with a nonisolated `Equatable` conformance).
        case known(@Sendable (Element, Element) -> Bool)
        /// Not looked up yet: the runtime is asked when a second value comes.
        case unresolved
        /// No dedupe: the element is not `Equatable`.
        case none

        /// `==` looked up at run time, or no dedupe.
        static func resolved(_ isEqual: (@Sendable (Element, Element) -> Bool)?) -> Equality {
            isEqual.map(Equality.known) ?? .none
        }
    }

    /// `==` for an `Equatable` element, nil for any other (no dedupe). A runtime conformance lookup:
    /// the first one per element type scans the binary's conformance records.
    private static func equality() -> (@Sendable (Element, Element) -> Bool)? {
        guard let type = Element.self as? any Equatable.Type else { return nil }
        return equality(type)
    }

    private static func equality<E: Equatable>(_: E.Type) -> @Sendable (Element, Element) -> Bool {
        { lhs, rhs in (lhs as? E) == (rhs as? E) }
    }

    public struct Iterator: AsyncIteratorProtocol {
        public typealias Failure = Never

        /// A ``NativeIterator`` on macOS 26 (a stored property cannot name a
        /// type that is newer than the deployment target).
        private let native: AnyObject?
        private var legacy: LegacyIterator?
        /// How a re-evaluation is compared with ``last``.
        private(set) var equality: Equality
        /// The last value emitted (not kept once the element is known not to be `Equatable`).
        private var last: Element?

        fileprivate init(native: AnyObject, equality: Equality) {
            self.native = native
            self.equality = equality
        }

        fileprivate init(legacy: LegacyIterator, equality: Equality, last: Element? = nil) {
            native = nil
            self.legacy = legacy
            self.equality = equality
            if case .none = equality {} else { self.last = last }
        }

        public mutating func next(isolation iteratorIsolation: isolated (any Actor)? = #isolation) async -> Element? {
            while let value = await nextEvaluation(isolation: iteratorIsolation) {
                if case .none = equality { return value }
                guard let previous = last else {
                    last = value
                    return value
                }
                guard let isEqual = resolveEquality() else {
                    last = nil
                    return value
                }
                // An equal re-evaluation wakes no consumer: wait for the next change.
                if isEqual(previous, value) { continue }
                last = value
                return value
            }
            return nil
        }

        /// `==` of the element, asked of the runtime the first time it is needed; nil: no dedupe.
        private mutating func resolveEquality() -> (@Sendable (Element, Element) -> Bool)? {
            switch equality {
            case .known(let isEqual): return isEqual
            case .none: return nil
            case .unresolved:
                equality = .resolved(ObservationStream.equality())
                if case .known(let isEqual) = equality { return isEqual }
                return nil
            }
        }

        private mutating func nextEvaluation(isolation iteratorIsolation: isolated (any Actor)?) async -> Element? {
            if #available(macOS 26, *), let native = native as? NativeIterator {
                return await native.next(isolation: iteratorIsolation)
            }
            return await legacy?.next(isolation: iteratorIsolation)
        }

        public mutating func next() async -> Element? {
            await next(isolation: #isolation)
        }
    }

    /// The system iterator in a box, so that ``Iterator`` can hold it.
    @available(macOS 26, *)
    fileprivate final class NativeIterator {
        private var base: Observations<Element, Never>.Iterator

        /// Each evaluation the system type makes runs as a scheduled task of `site` (``ObservationSite/evaluate(_:)``);
        /// the system type's own hop and tracking are unchanged.
        init(_ emit: @escaping @MainActor @Sendable () -> Element, site: ObservationSite) {
            base = Observations<Element, Never>({ @MainActor in site.evaluate { emit() } }).makeAsyncIterator()
        }

        func next(isolation iteratorIsolation: isolated (any Actor)?) async -> Element? {
            await base.next(isolation: iteratorIsolation)
        }
    }

    /// The macOS 14 and 15 iterator (see the type comment).
    fileprivate struct LegacyIterator {
        private var emit: (@MainActor @Sendable () -> Element)?
        private let state: ChangeState
        private var started: Bool

        init(emit: @escaping @MainActor @Sendable () -> Element, site: ObservationSite) {
            self.emit = emit
            state = ChangeState(site: site)
            started = false
        }

        /// An iterator whose first evaluation already ran with `state`'s tracking (`current(_:)`).
        init(emit: @escaping @MainActor @Sendable () -> Element, state: ChangeState) {
            self.emit = emit
            self.state = state
            started = true
        }

        mutating func next(isolation iteratorIsolation: isolated (any Actor)?) async -> Element? {
            guard let emit else { return nil }
            let state = state
            if started {
                await withTaskCancellationHandler { await state.waitForChange() } onCancel: { state.cancel() }
                if !Task.isCancelled { await state.site.waitUntilMayEvaluate() }
            }
            started = true
            guard !Task.isCancelled else {
                finish()
                return nil
            }
            return await Self.track(emit, state: state)
        }

        private mutating func finish() {
            emit = nil
            state.cancel()
        }

        /// Evaluates `emit` with fresh tracking, as one scheduled task of the stream's site
        /// (``ObservationSite/evaluate(_:)``: the tracking's own cost is in the task's time). The `await`
        /// at the call site is the hop to the main actor (no hop when the iterator already runs there, as
        /// with the system type).
        @MainActor
        static func track(_ emit: @MainActor @Sendable () -> Element, state: ChangeState) -> Element {
            state.site.evaluate {
                let (value, registration) = state.site.tracking {
                    CancellableTracking.track {
                        emit()
                    } onChange: { [weak state] in // weak: a dropped iterator's state ends, and its deinit cancels
                        guard let state else { return }
                        state.site.woke()
                        ObservationWakes.record(site: state.site, instance: ObjectIdentifier(state))
                        state.changed()
                    }
                }
                state.armed(registration)
                return value
            }
        }
    }

    /// The handoff between the tracking's will-set callback (any thread) and
    /// the one waiting `next()`.
    fileprivate final class ChangeState: Sendable {
        private struct Inner {
            var waiter: CheckedContinuation<Void, Never>?
            var dirty = false
            var cancelled = false
            /// The last evaluation's registration, cancelled with the stream (an ended one otherwise stayed).
            var registration: CancellableTracking?
        }

        private let inner = Mutex(Inner())
        /// The stream's `#fileID:#line` (``ObservationWakes``).
        let site: ObservationSite

        init(site: ObservationSite) {
            self.site = site
        }

        /// The iterator is gone (its consumer stopped iterating without cancelling): its last registration goes too.
        deinit { inner.withLock { $0.registration }?.cancel() }

        /// The will-set callback: wakes the waiting `next()`, or marks the
        /// state dirty so the next `next()` does not wait.
        func changed() {
            let waiter = inner.withLock { s -> CheckedContinuation<Void, Never>? in
                guard let waiter = s.waiter else {
                    s.dirty = true
                    return nil
                }
                s.waiter = nil
                return waiter
            }
            waiter?.resume()
        }

        /// The registration of the evaluation that just ran; one cancelled before it ends at once.
        func armed(_ registration: CancellableTracking) {
            let cancelled = inner.withLock { s -> Bool in
                if !s.cancelled { s.registration = registration }
                return s.cancelled
            }
            if cancelled { registration.cancel() }
        }

        /// Ends every wait now and later, and the armed registration.
        func cancel() {
            let (waiter, registration) = inner.withLock { s -> (CheckedContinuation<Void, Never>?, CancellableTracking?) in
                s.cancelled = true
                defer { (s.waiter, s.registration) = (nil, nil) }
                return (s.waiter, s.registration)
            }
            registration?.cancel()
            waiter?.resume()
        }

        /// Returns after the next change, at once when a change came since the
        /// last evaluation or the iteration was cancelled.
        /// Runs on the caller's isolation (nonisolated(nonsending)).
        func waitForChange() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow = inner.withLock { s -> Bool in
                    if s.cancelled || s.dirty {
                        s.dirty = false
                        return true
                    }
                    s.waiter = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        }
    }
}

/// An `Equatable` element's `==` is known where the stream is made, so no stream of one asks the runtime
/// whether its element is `Equatable` (a conformance lookup that scans the binary's conformance records
/// the first time per type: most of 26-31 ms on the main thread after a reopen's first window, REOPEN-F7).
/// The unconstrained ones are `@_disfavoredOverload`, so Swift picks these for every call site whose element is
/// `Equatable` with a nonisolated conformance (the plain ranking picked the unconstrained ones): the standard
/// library's values and `nonisolated` types. A main-actor type's own conformance (the app modules' default
/// isolation with InferIsolatedConformances) cannot meet `Element: Equatable` on a `Sendable` element: its
/// stream keeps the run-time lookup.
extension ObservationStream where Element: Equatable {
    /// Makes a sequence of the values of `emit`, as the unconstrained initializer does; an equal
    /// re-evaluation wakes no consumer.
    public init(_ emit: @escaping @MainActor @Sendable () -> Element, fileID: StaticString = #fileID, line: UInt = #line) {
        self.init(emit, site: ObservationSite(fileID: fileID, line: line), primed: nil, knownEquality: { $0 == $1 })
    }

    /// ``ObservationStream/current(_:)`` for an `Equatable` element.
    @MainActor
    public static func current(_ emit: @escaping @MainActor @Sendable () -> Element, fileID: StaticString = #fileID,
                               line: UInt = #line) -> (value: Element, later: ObservationStream) {
        primedStream(emit, site: ObservationSite(fileID: fileID, line: line), knownEquality: { $0 == $1 })
    }
}

/// A stream value that is emitted on every re-evaluation, equal to the last
/// one or not: the explicit trigger (I1) for a consumer that must run again
/// when an input changed but the value did not (a remount on reinstall of
/// the same version, a refresh after a daemon restart), or whose own apply
/// path can move its view off the last emitted value (it then compares
/// against what it applied, not against what the stream emitted last).
///
///     for await state in ObservationStream({ ObservationTrigger(model.state) }) { apply(state.value) }
public struct ObservationTrigger<Value: Sendable>: Sendable {
    public let value: Value
    public init(_ value: Value) { self.value = value }
}

/// DEBUG opt-in to the system-iterator path (`CMUX_NEXT_DEBUG_NATIVE_OBSERVATIONS=1`), for its fix.
struct ObservationStreamNativeOptIn {
    static let enabled: Bool = {
        #if DEBUG
        guard let raw = getenv("CMUX_NEXT_DEBUG_NATIVE_OBSERVATIONS") else { return false }
        return String(cString: raw) == "1"
        #else
        return false
        #endif
    }()
}
