import CmuxNextCompat
import CmuxNextMobile
import CmuxNextSettings

extension MobileHostSupervisor {
    /// Follows the person's switches hostd hears on its stdin, `mobile.siteDataHandoff`,
    /// `mobile.phoneFolderAccess` and where the person is (`mobile.phoneAlerts`), until the returned task is
    /// cancelled: the iPhone host keeps it and cancels it on stop. The supervisor keeps each value and replays it to every hostd launch.
    nonisolated func followSwitches(of settings: @escaping @MainActor @Sendable () -> SettingsController?) -> Task<Void, Never> {
        Task {
            async let folders: Void = self.followFolderAccess(of: settings)
            async let presence: Void = self.followPresence(of: settings)
            for await enabled in ObservationStream({ settings()?.snapshot.mobile.siteDataHandoff ?? false }) {
                await self.setSiteDataHandoff(enabled: enabled)
            }
            await folders
            await presence
        }
    }

    /// Where the person is (``AskPresence``) and `mobile.phoneAlerts`, for an agent's ask on the phone (CMUX-2252).
    private nonisolated func followPresence(of settings: @escaping @MainActor @Sendable () -> SettingsController?) async {
        let presence = await AskPresence.started()
        let alerts = { @MainActor @Sendable in settings()?.snapshot.mobile.phoneAlerts ?? MobileSettings.phoneAlertsDefault }
        for await (away, always) in ObservationStream({ (presence.away, alerts() == .always) }) {
            await self.setPresence(away: away, ringsAlways: always)
        }
        await presence.stop()
    }

    private nonisolated func followFolderAccess(of settings: @escaping @MainActor @Sendable () -> SettingsController?) async {
        for await enabled in ObservationStream({ settings()?.snapshot.mobile.phoneFolderAccess ?? MobileSettings.phoneFolderAccessDefault }) {
            await self.setPhoneFolderAccess(enabled: enabled)
        }
    }
}
