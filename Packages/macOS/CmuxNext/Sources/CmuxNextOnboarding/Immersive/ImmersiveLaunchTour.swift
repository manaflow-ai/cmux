public import CmuxNextSettings
public import Foundation

/// The tour and workspace restore can finish in either order. The first tour's
/// result drives setup once restore finishes. Replays leave that result alone.
@MainActor
public final class ImmersiveLaunchTour {
    private var completed: Bool?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var restoreTask: Task<Void, Never>?
    public var finished: Bool { completed != nil }

    public init() {}

    public func waitUntilFinished() async {
        guard !finished else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    public func finish(completed: Bool, defaults: UserDefaults) {
        if !finished { self.completed = completed }
        FirstLaunchOnboarding(defaults: defaults).markDemoFinished()
        let waiting = waiters
        waiters.removeAll()
        for waiter in waiting { waiter.resume() }
    }

    public func afterRestore(
        defaults: UserDefaults,
        settings: @escaping @MainActor () -> SettingsController?,
        restoreWorkspaces: @escaping @MainActor () async -> Void,
        showSetup: @escaping @MainActor () -> Void,
        onSkip: @escaping @MainActor () async -> Void
    ) {
        restoreTask?.cancel()
        restoreTask = Task {
            await waitUntilFinished()
            guard !Task.isCancelled else { return }
            await ImmersiveTourSettingsStore(defaults: defaults).restorePending(into: settings())
            guard !Task.isCancelled else { return }
            await restoreWorkspaces()
            guard !Task.isCancelled else { return }
            if completed == true { showSetup() }
            else { await onSkip() }
        }
    }
}
