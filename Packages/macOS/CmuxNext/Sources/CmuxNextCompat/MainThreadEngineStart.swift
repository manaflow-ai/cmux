/// Main-thread time spent in a declared engine start step: Chromium's
/// `CefInitialize` and its first browser window (`CEFRuntime`,
/// `CEFPaneHost`). Chromium requires both on the main thread, and each holds
/// it for a time no control request can shorten (0.1 s on a fast Mac, 0.8 s or
/// more in a macOS 26 VM, mostly waiting on page-ins and the window server).
///
/// Control deadlines do not count this time (`ControlDeadline`,
/// `MainActorWorkQueue`): when a request's deadline comes, the time the main
/// thread spent in a step since the request started moves the deadline out,
/// and while a step still runs the deadline waits for the step's end (the
/// lifecycle signal, never a poll). A request that waited only on its own
/// work still times out at its deadline. ``maxCredit`` bounds what one
/// request gets back, also while a step still runs, so a step that never
/// ends (a hung CefInitialize, a modal run loop inside Chromium's work)
/// holds a request at most that much longer.
public final class MainThreadEngineStart: Sendable {
    public static let shared = MainThreadEngineStart()

    /// The most step time one request gets back.
    public static let maxCredit: Duration = .seconds(30)

    private struct State {
        /// Time of every step that ended.
        var finished: Duration = .zero
        /// Start of the step that runs now (steps do not nest; an inner one
        /// only counts as the outer one).
        var activeSince: ContinuousClock.Instant?
        var depth = 0
        var nextWaiter = 0
        var waiters: [Int: CheckedContinuation<Void, Never>] = [:]
    }

    /// A ``total`` read when a request started, with the clock it was read from: whoever gets the
    /// mark counts the same time as the request's router (``ControlRouter/Configuration/uncountedMainThreadTime``).
    public struct Mark: Sendable {
        public let clock: MainThreadEngineStart
        public let total: Duration
        /// The request's own main-thread work, which its clock does not credit; nil on the app's clock.
        let own: OwnWork?

        /// `deadline` moved out by the step time since this mark, at most the clock's ``credit``.
        public func movedDeadline(_ deadline: ContinuousClock.Instant) -> ContinuousClock.Instant {
            clock.movedDeadline(deadline, countingFrom: total + (own?.total ?? .zero))
        }

        /// Returns once `deadline`, moved out by the step time since this mark, has passed.
        /// Throws `CancellationError` when the task is cancelled.
        public func waitPast(_ deadline: ContinuousClock.Instant) async throws {
            guard own != nil else { return try await clock.waitPast(deadline, countingFrom: total) }
            var target = deadline
            // wakeup-allow: each turn sleeps to the moved deadline; tests only (the app's clock has no own work)
            while true {
                // wakeup-allow: one-shot request deadline, cancelled when the request answers
                try await Task.sleep(until: target, clock: .continuous)
                let moved = movedDeadline(deadline)
                guard moved > .now else { return }
                target = max(moved, .now + .milliseconds(10))
            }
        }

        /// Runs a step of the request's own main-thread work. A clock made with `exceptOwnWork` does
        /// not credit it, so a request that holds the main thread itself still times out.
        public func runningOwnWork<T, E: Error>(_ body: () throws(E) -> T) throws(E) -> T {
            guard let own else { return try body() }
            own.begin()
            defer { own.end() }
            return try body()
        }
    }

    /// The main-thread time one request's own steps took so far, one that runs now included.
    final class OwnWork: Sendable {
        private struct Held {
            var finished: Duration = .zero
            var since: ContinuousClock.Instant?
        }

        private let state = Mutex(Held())

        var total: Duration { state.withLock { $0.finished + ($0.since.map { .now - $0 } ?? .zero) } }

        func begin() { state.withLock { $0.since = .now } }

        func end() {
            state.withLock { state in
                state.finished += state.since.map { .now - $0 } ?? .zero
                state.since = nil
            }
        }
    }

    private let state = Mutex(State())

    /// The most step time one request gets back from this clock.
    public let credit: Duration

    /// Whether a request's own main-thread steps are left out of what it gets back (``Mark/runningOwnWork(_:)``).
    /// Off for the app: a request that starts Chromium itself still gets that time back.
    private let exceptOwnWork: Bool

    public init(credit: Duration = MainThreadEngineStart.maxCredit, exceptOwnWork: Bool = false) {
        self.credit = credit
        self.exceptOwnWork = exceptOwnWork
    }

    /// ``total`` as of now, for a request that starts now.
    public var mark: Mark { Mark(clock: self, total: total, own: exceptOwnWork ? OwnWork() : nil) }

    /// Runs `body`, a synchronous main-thread engine start step, and counts
    /// its time as step time.
    public func run<T, E: Error>(_ body: () throws(E) -> T) throws(E) -> T {
        begin()
        defer { end() }
        return try body()
    }

    /// Counts the time until `body` returns as step time, for a body that waits instead of
    /// holding the main thread itself.
    public func counting(_ body: () async -> Void) async {
        begin()
        defer { end() }
        await body()
    }

    /// Step time so far, a step that runs now included.
    public var total: Duration {
        state.withLock { state in
            state.finished + (state.activeSince.map { .now - $0 } ?? .zero)
        }
    }

    public var isRunning: Bool { state.withLock { $0.activeSince != nil } }

    /// `deadline` moved out by the step time since `mark`, at most ``credit``.
    public func movedDeadline(_ deadline: ContinuousClock.Instant, countingFrom mark: Duration) -> ContinuousClock.Instant {
        deadline + min(max(total - mark, .zero), credit)
    }

    /// Returns when no step runs (at once when none does), at `limit`, or
    /// when the task is cancelled.
    public func waitUntilIdle(until limit: ContinuousClock.Instant) async {
        let id = state.withLock { state -> Int? in
            guard state.activeSince != nil else { return nil }
            state.nextWaiter += 1
            return state.nextWaiter
        }
        guard let id else { return }
        let bound = Task { [weak self] in
            // wakeup-allow: one-shot bound of a wait for a step's end, cancelled when the step ends
            do { try await Task.sleep(until: limit, clock: .continuous) } catch { return }
            self?.state.withLock { $0.waiters.removeValue(forKey: id) }?.resume()
        }
        defer { bound.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow = state.withLock { state -> Bool in
                    // A bound that fired before this waiter was stored found nothing to resume.
                    guard state.activeSince != nil, !Task.isCancelled, ContinuousClock.now < limit else { return true }
                    state.waiters[id] = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        } onCancel: {
            state.withLock { $0.waiters.removeValue(forKey: id) }?.resume()
        }
    }

    /// Sleeps until `deadline` moved out by the step time since `mark` (a
    /// ``total`` read when the request started), at most ``credit``.
    /// Throws `CancellationError` when the task is cancelled.
    public func waitPast(_ deadline: ContinuousClock.Instant, countingFrom mark: Duration) async throws {
        var target = deadline
        // wakeup-allow: each turn sleeps to a deadline or waits for a step's end; it ends at the moved deadline
        while true {
            // wakeup-allow: one-shot request deadline, cancelled when the request answers
            try await Task.sleep(until: target, clock: .continuous)
            await waitUntilIdle(until: deadline + credit)
            try Task.checkCancellation()
            let moved = movedDeadline(deadline, countingFrom: mark)
            guard moved > .now else { return }
            target = moved
        }
    }

    /// Thrown by ``race(deadline:countingFrom:timeout:_:)`` when the deadline passes first.
    public struct DeadlineExceeded: Error, Sendable {
        public init() {}
    }

    /// Races async work against `deadline` without waiting for the loser, crediting engine-start time.
    public func race<T: Sendable>(
        deadline: ContinuousClock.Instant,
        countingFrom mark: Mark? = nil,
        timeout: @autoclosure () -> any Error = DeadlineExceeded(),
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let timeoutError = timeout()
        let mark = mark ?? self.mark
        let race = Race<T>()
        return try await withCheckedThrowingContinuation { continuation in
            race.begin(continuation)
            let work = Task {
                do {
                    race.finish(.success(try await operation()))
                } catch {
                    race.finish(.failure(error))
                }
            }
            let timer = Task {
                // wakeup-allow: one-shot request deadline, cancelled when the body answers
                do { try await mark.waitPast(deadline) } catch { return }
                if race.finish(.failure(timeoutError)) { work.cancel() }
            }
            race.onFinish { timer.cancel() }
        }
    }

    private final class Race<T: Sendable>: Sendable {
        private struct State {
            var continuation: CheckedContinuation<T, any Error>?
            var done = false
            var cleanup: (@Sendable () -> Void)?
        }

        private let state = Mutex(State())

        func begin(_ continuation: CheckedContinuation<T, any Error>) {
            state.withLock { $0.continuation = continuation }
        }

        func onFinish(_ cleanup: @escaping @Sendable () -> Void) {
            let runNow = state.withLock { state -> Bool in
                if state.done { return true }
                state.cleanup = cleanup
                return false
            }
            if runNow { cleanup() }
        }

        @discardableResult
        func finish(_ result: Result<T, any Error>) -> Bool {
            let (continuation, cleanup) = state.withLock { state -> (CheckedContinuation<T, any Error>?, (@Sendable () -> Void)?) in
                guard !state.done else { return (nil, nil) }
                state.done = true
                defer {
                    state.continuation = nil
                    state.cleanup = nil
                }
                return (state.continuation, state.cleanup)
            }
            guard let continuation else { return false }
            continuation.resume(with: result)
            cleanup?()
            return true
        }
    }

    private func begin() {
        state.withLock { state in
            if state.depth == 0 { state.activeSince = .now }
            state.depth += 1
        }
    }

    private func end() {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.depth -= 1
            guard state.depth == 0, let since = state.activeSince else { return [] }
            state.finished += .now - since
            state.activeSince = nil
            defer { state.waiters.removeAll() }
            return Array(state.waiters.values)
        }
        for waiter in waiters { waiter.resume() }
    }
}
