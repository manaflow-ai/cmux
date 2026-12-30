public import CmuxNextCompat
import Dispatch
import CmuxNextWakeups

/// Asks a macOS service that may never answer, off the main thread and with a limit.
///
/// `SMAppService.status`, `register()` and `unregister()` are synchronous calls to a system daemon (`smd`). They
/// answer in milliseconds, and they never return while that daemon is stuck. Asked on the main thread at launch,
/// a stuck daemon left cmux open with an empty first window for good.
///
/// ``ask(_:)`` runs the call on a thread of its own and returns nil when no answer came within ``limit``: the
/// caller then knows nothing, and changes nothing. A call that is still out keeps that one thread and no more:
/// until it returns, the next ``ask(_:)`` answers nil at once instead of queueing behind it.
///
/// ```swift
/// let call = SystemServiceCall(owner: "iphone.standbyAgentCall")
/// guard let status = try await call.ask({ SMAppService.agent(plistName: name).status }) else { return .unknown }
/// ```
public nonisolated final class SystemServiceCall: Sendable {
    /// How long ``ask(_:)`` waits for an answer.
    public let limit: Duration
    private let owner: String
    private let clock: any Clock<Duration>
    /// Its own lanes: a stuck call never takes one of the app's shared system slots.
    private let work: BackgroundWork
    /// Whether a call has not returned yet (also one whose caller already got nil).
    // concurrency-allow: one flag, read and set synchronously by the caller and the lane thread (lock carve-out: no I/O under it).
    private let isOut = Mutex(false)

    /// - Parameters:
    ///   - owner: names the lane's queue and the deadline in the wakeup ledger.
    ///   - limit: how long ``ask(_:)`` waits; a healthy service answers in milliseconds.
    ///   - clock: the deadline's clock; tests pass their own.
    public init(owner: String, limit: Duration = .seconds(5), clock: any Clock<Duration> = ContinuousClock()) {
        self.owner = owner
        self.limit = limit
        self.clock = clock
        work = BackgroundWork(cpuWidth: 1, label: owner)
    }

    /// Runs `body` off the main thread and returns its result, or nil when it did not return within ``limit`` or an
    /// earlier call is still out. A `body` that had not started when the limit passed never runs.
    ///
    /// - Throws: what `body` throws within the limit.
    public func ask<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T? {
        let isFree = isOut.withLock { isOut -> Bool in
            defer { isOut = true }
            return !isOut
        }
        guard isFree else { return nil }
        let deadline = DemandTimer(owner: owner, clock: clock)
        return try await withCheckedThrowingContinuation { (caller: CheckedContinuation<T?, any Error>) in
            let answer = Answer(caller)
            deadline.schedule(after: limit, reason: "a macOS service did not answer") { answer.give(.success(nil)) }
            work.post(.userVisible, mayBlock: .system) { [self] in
                let result = answer.isGiven ? .success(nil) : Result<T?, any Error> { try body() }
                isOut.withLock { $0 = false }
                deadline.cancel()
                answer.give(result)
            }
        }
    }

    /// Resumes the caller once, with whichever comes first: the service's answer or the limit.
    private nonisolated final class Answer<T: Sendable>: Sendable {
        // concurrency-allow: the caller's continuation, taken once by the lane thread or the deadline (lock carve-out: resumed outside it).
        private let caller: Mutex<CheckedContinuation<T?, any Error>?>

        init(_ caller: CheckedContinuation<T?, any Error>) {
            self.caller = Mutex(caller)
        }

        var isGiven: Bool { caller.withLock { $0 == nil } }

        func give(_ result: Result<T?, any Error>) {
            let waiting = caller.withLock { caller -> CheckedContinuation<T?, any Error>? in
                defer { caller = nil }
                return caller
            }
            waiting?.resume(with: result)
        }
    }
}
