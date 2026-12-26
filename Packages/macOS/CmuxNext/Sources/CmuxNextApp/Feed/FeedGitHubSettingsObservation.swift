import CmuxNextCompat
import CmuxNextSettings

/// Owns the post-frame settings subscription for FeedService. The task never
/// retains this owner, and stopping or replacing it ends a suspended iterator.
@MainActor
final class FeedGitHubSettingsObservation {
    private var task: Task<Void, Never>?

    @discardableResult
    func follow(_ settings: SettingsController, apply: @escaping @MainActor (FeedGitHubSettings) -> Void) -> Task<Void, Never> {
        stop()
        // task-owner: FeedGitHubSettingsObservation.task; cancelled on replacement, stop and deinit.
        let observation = Task {
            await settings.waitForLoad(atLeast: 1)
            guard !Task.isCancelled else { return }
            for await github in ObservationStream({ settings.snapshot.feedGitHub }) {
                guard !Task.isCancelled else { return }
                apply(github)
            }
        }
        task = observation
        return observation
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    deinit { task?.cancel() }
}
