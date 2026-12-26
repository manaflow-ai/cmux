import CmuxNextCompat
import CmuxNextMobile
import CmuxNextSettings

extension MobileHostSupervisor {
    /// Follows the person's switches hostd hears on its stdin, `mobile.siteDataHandoff` and
    /// `mobile.phoneFolderAccess`, until the returned task is cancelled: the iPhone host keeps it
    /// and cancels it on stop. The supervisor keeps each value and replays it to every hostd launch.
    nonisolated func followSwitches(of settings: @escaping @MainActor @Sendable () -> SettingsController?) -> Task<Void, Never> {
        Task {
            async let folders: Void = self.followFolderAccess(of: settings)
            for await enabled in ObservationStream({ settings()?.snapshot.mobile.siteDataHandoff ?? MobileSettings.siteDataHandoffDefault }) {
                await self.setSiteDataHandoff(enabled: enabled)
            }
            await folders
        }
    }

    private nonisolated func followFolderAccess(of settings: @escaping @MainActor @Sendable () -> SettingsController?) async {
        for await enabled in ObservationStream({
            let settings = settings()
            let on = settings?.snapshot.mobile.phoneFolderAccess ?? MobileSettings.phoneFolderAccessDefault
            // An organization can keep files on this Mac.
            return on && settings?.managedPolicy["DisableFileTransfer"] != .bool(true)
        }) {
            await self.setPhoneFolderAccess(enabled: enabled)
        }
    }
}
