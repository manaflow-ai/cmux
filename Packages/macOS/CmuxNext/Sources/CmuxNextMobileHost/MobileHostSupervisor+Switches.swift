import CmuxNextCompat
import CmuxNextMobile
import CmuxNextPageContract

extension MobileHostSupervisor {
    /// Follows the person's switches hostd hears on its stdin, `mobile.siteDataHandoff` and
    /// `mobile.phoneFolderAccess`, until the returned task is cancelled: the iPhone host keeps it
    /// and cancels it on stop. The supervisor keeps each value and replays it to every hostd launch.
    nonisolated func followSwitches(of settings: @escaping @MainActor @Sendable () -> (any MobileHostSettingsAccess)?) -> Task<Void, Never> {
        Task {
            async let folders: Void = self.followFolderAccess(of: settings)
            for await enabled in ObservationStream({ settings()?.siteDataHandoff ?? true }) {
                await self.setSiteDataHandoff(enabled: enabled)
            }
            await folders
        }
    }

    private nonisolated func followFolderAccess(of settings: @escaping @MainActor @Sendable () -> (any MobileHostSettingsAccess)?) async {
        for await enabled in ObservationStream({ settings()?.phoneFolderAccess ?? true }) {
            await self.setPhoneFolderAccess(enabled: enabled)
        }
    }
}
