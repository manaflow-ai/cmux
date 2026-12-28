import CmuxNextCompat
public import CmuxNextSettings

extension MacScreenHubHost {
    /// Follows the setting used by each new session's screen host.
    public func followFastRefreshSetting(_ settings: SettingsController) {
        let (fastRefresh, laterFastRefresh) = ObservationStream.current({ settings.snapshot.remote.fastRefreshWhileSharing })
        raiseRefresh = fastRefresh
        // task-owner: app-lifetime settings observation, made once at launch (AppDelegate); event-driven, holds the hub host weakly
        Task { [weak self] in
            for await on in laterFastRefresh { self?.raiseRefresh = on }
        }
    }
}
