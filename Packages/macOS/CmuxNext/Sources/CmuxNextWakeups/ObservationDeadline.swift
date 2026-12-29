public import CmuxNextCompat

/// Waits until `condition` holds (an Observation of a store) or `limit`
/// passes on a `DemandTimer`, whichever comes first; resumes once. Single-shot:
/// a second concurrent or post-completion `until(_:limit:)` returns immediately
/// without leaking or overwriting an in-flight wait. An undo that must wait for
/// the daemon's records to arrive uses it (moved out of CmuxNextApp, code-quality.md SW14).
@MainActor
public final class ObservationDeadline {
    /// Explicit single-shot lifecycle phase (kept internal so callers cannot resume the live continuation).
    enum Phase: CustomStringConvertible {
        case idle
        case waiting(CheckedContinuation<Void, Never>, watch: Task<Void, Never>)
        case done

        var description: String {
            switch self {
            case .idle: "idle"
            case .waiting: "waiting"
            case .done: "done"
            }
        }
    }

    private(set) var phase: Phase = .idle
    /// Stable lowercase phase label for accessibility and diagnostics.
    public var phaseLabel: String { phase.description }
    private let timer: DemandTimer

    public init(owner: String, clock: any Clock<Duration> = ContinuousClock()) {
        timer = DemandTimer(owner: owner, clock: clock)
    }

    /// Suspends until `condition` returns `true` or `limit` elapses. When `honorsTaskCancellation` is
    /// `true` (default), cancellation of the caller's task ends the wait immediately; pass `false` for
    /// ordered waits whose contract keeps waiting until the condition, explicit ``cancel()``, or `limit`.
    public func until(_ condition: @escaping @MainActor @Sendable () -> Bool,
                      limit: Duration,
                      honorsTaskCancellation: Bool = true) async {
        guard case .idle = phase else { return }
        if honorsTaskCancellation, Task.isCancelled {
            finish()
            return
        }
        if honorsTaskCancellation {
            await withTaskCancellationHandler {
                await suspendUntil(condition, limit: limit)
            } onCancel: {
                MainDelivery().run { [weak self] in self?.cancel() }
            }
        } else {
            await suspendUntil(condition, limit: limit)
        }
    }

    private func suspendUntil(_ condition: @escaping @MainActor @Sendable () -> Bool, limit: Duration) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            guard case .idle = phase else {
                continuation.resume()
                return
            }
            let (done, stream) = ObservationStream.current(condition)
            guard !done else {
                finish()
                continuation.resume()
                return
            }
            // task-owner: this wait (cancelled and released when leaving `.waiting` in finish); event-driven (Observation)
            let watch = Task { @MainActor [weak self] in
                for await done in stream where done { break }
                self?.finish()
            }
            phase = .waiting(continuation, watch: watch)
            timer.schedule(after: limit) { @MainActor [weak self] in self?.finish() }
        }
    }

    /// Ends the wait now, as its limit would (its owner no longer needs it): the watch and the timer stop and
    /// `until` returns; a wait that starts later returns at once.
    public func cancel() {
        finish()
    }

    private func finish() {
        let previous = phase
        phase = .done
        timer.cancel()
        if case .waiting(let continuation, let watch) = previous {
            watch.cancel()
            continuation.resume()
        }
    }
}
