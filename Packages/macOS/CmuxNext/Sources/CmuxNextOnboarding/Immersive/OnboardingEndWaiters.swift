/// Who waits for the immersive onboarding to end: the launch's steps after it (the first chat, the CLI offer)
/// run only once it is gone, so nothing shows beside it. Also tracks whether this launch already started the
/// onboarding (e.g. from the launch curtain) so dismissing it before restore never opens a second one.
@MainActor
public final class OnboardingEndWaiters {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    public private(set) var startedForLaunch = false

    public init() {}

    public func markStartedForLaunch() { startedForLaunch = true }

    /// Runs `show` once per launch unless the onboarding already started (e.g. at the curtain), then awaits its end.
    public func runOnceForLaunch(isPresented: () -> Bool, show: () -> Void) async {
        if !startedForLaunch && !isPresented() {
            startedForLaunch = true
            show()
        }
        await untilEnded(presented: isPresented())
    }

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
