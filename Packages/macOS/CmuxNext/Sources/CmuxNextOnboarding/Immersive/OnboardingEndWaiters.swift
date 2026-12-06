/// Who waits for the immersive onboarding to end: the launch's steps after it (the first chat, the CLI offer)
/// run only once it is gone, so nothing shows beside it.
@MainActor
public final class OnboardingEndWaiters {
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    /// Returns at once unless `presented`, else once ``finished()`` runs (the onboarding completed or was skipped).
    public func untilEnded(presented: Bool) async {
        guard presented else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    /// The onboarding ended: every waiter goes on.
    public func finished() {
        let resumed = waiters
        waiters = []
        resumed.forEach { $0.resume() }
    }
}
