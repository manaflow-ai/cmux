import CmuxNextImportCards; import CmuxNextCompat
import CmuxNextSettings

extension AppServices: BrowserImportGateHost {
    var browserImportSettings: (any BrowserImportSettingsAccess)? { settings.map(BrowserImportSettingsAdapter.init) }
    func browserImportTurnedOff() { onboarding.importTurnedOff() }
    func setBrowserHistorySyncPaused(_ paused: Bool) async { await onboarding.historySync.setPaused(paused) }
    func setBrowserCookieSyncPaused(_ paused: Bool) async { await onboarding.cookieSyncGate.setPausedBySetting(paused) }
    /// `browser.import.enabled`; on while settings are not loaded.
    var browserImportEnabled: Bool { BrowserImportGate(host: self).isEnabled }
}
