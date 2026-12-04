import CmuxNextCompat

/// Waits until `condition` holds (an Observation of a store) or `limit`
/// passes on a `DemandTimer`, whichever comes first; resumes once. An undo
/// that must wait for the daemon's records to arrive uses it (moved out of
/// CmuxNextApp, code-quality.md SW14).
@MainActor
public final class ObservationDeadline {
    private var continuation: CheckedContinuation<Void, Never>?
    private var watch: Task<Void, Never>?
    /// `cancel` came: a wait that starts after it returns at once.
    private var cancelled = false
    private let timer: DemandTimer

    public init(owner: String) {
        timer = DemandTimer(owner: owner)
    }

    public func until(_ condition: @escaping @MainActor @Sendable () -> Bool, limit: Duration) async {
        guard !cancelled else { return }
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            // task-owner: this wait (cancelled in finish); event-driven (Observation)
            watch = Task { @MainActor [weak self] in
                for await done in ObservationStream(condition) where done { break }
                self?.finish()
            }
            timer.schedule(after: limit) { @MainActor [weak self] in self?.finish() }
        }
    }

    /// Ends the wait now, as its limit would (its owner no longer needs it): the watch and the timer stop and
    /// `until` returns; a wait that starts later returns at once.
    public func cancel() {
        cancelled = true
        finish()
    }

    private func finish() {
        watch?.cancel()
        timer.cancel()
        continuation?.resume()
        continuation = nil
    }
}
