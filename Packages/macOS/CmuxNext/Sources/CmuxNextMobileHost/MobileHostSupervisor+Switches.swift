import CmuxNextCompat
import CmuxNextMobile
import CmuxNextSettings

extension MobileHostSupervisor {
    /// Follows the person's switches hostd hears on its stdin, `mobile.siteDataHandoff`,
    /// `mobile.phoneFolderAccess` and `mobile.phoneAlerts`, until the returned task is
    /// cancelled: the iPhone host keeps it and cancels it on stop. The supervisor keeps each value and replays it to every hostd launch.
    nonisolated func followSwitches(of settings: @escaping @MainActor @Sendable () -> SettingsController?) -> Task<Void, Never> {
        Task {
            async let folders: Void = self.followFolderAccess(of: settings)
            async let alerts: Void = self.followPhoneAlerts(of: settings)
            for await enabled in ObservationStream({ settings()?.snapshot.mobile.siteDataHandoff ?? MobileSettings.siteDataHandoffDefault }) {
                await self.setSiteDataHandoff(enabled: enabled)
            }
            await folders
            await alerts
        }
    }

    /// `mobile.phoneAlerts`, for an agent's ask on the phone (CMUX-2252); hostd reads where the person is itself.
    private nonisolated func followPhoneAlerts(of settings: @escaping @MainActor @Sendable () -> SettingsController?) async {
        for await always in ObservationStream({ (settings()?.snapshot.mobile.phoneAlerts ?? MobileSettings.phoneAlertsDefault) == .always }) {
            await self.setPhoneAlerts(ringsAlways: always)
        }
    }

    private nonisolated func followFolderAccess(of settings: @escaping @MainActor @Sendable () -> SettingsController?) async {
        for await enabled in ObservationStream({ settings()?.snapshot.mobile.phoneFolderAccess ?? MobileSettings.phoneFolderAccessDefault }) {
            await self.setPhoneFolderAccess(enabled: enabled)
        }
    }
}
