import CmuxNextBrowserTabs
import CmuxNextCompat
import CmuxNextDesignTokens
import CmuxNextSettings
import Observation

/// The live `browser.defaultEngine`: follows cmux.json, and the default
/// engine actions set it at once before their file write comes back through
/// the watcher (like density). Observable so the Chromium warm-start policy
/// can follow it.
@MainActor
@Observable
final class BrowserEnginePreference {
    var defaultEngine: BrowserDefaultEngine = .fallback
    /// The live `browser.siteEngines`, plus `browser.learnedWebKitSites` on WebKit with the `learned`
    /// DRM fallback (`BrowserDRMFallback`): sites that open in a set engine.
    var siteEngines: BrowserSiteEngines = .fallback
    @ObservationIgnored private var observation: Task<Void, Never>?
    @ObservationIgnored private var siteObservation: Task<Void, Never>?

    /// Applies every loaded snapshot's value.
    func follow(_ settings: SettingsController) {
        observation?.cancel()
        observation = Task { [weak self] in
            for await engine in ObservationStream({ settings.loaded(\.browserDefaultEngine) }) {
                guard let self else { return }
                if self.defaultEngine != engine { self.defaultEngine = engine }
            }
        }
        siteObservation?.cancel()
        siteObservation = Task { [weak self] in
            for await rules in ObservationStream({ BrowserDRMFallback(variant: VariantSwitch.browserDRMFallback.current).rules(settings.loaded(\.browserSiteEngines)) }) {
                guard let self else { return }
                if self.siteEngines != rules { self.siteEngines = rules }
            }
        }
    }
}

extension AppServices {
    /// What a new browser tab opens when nothing asked for a page:
    /// `browser.newTabPage`, else the engine's New Tab page (Chromium's
    /// chrome://newtab/, where new-tab extensions show; WebKit's blank page).
    func newTabAddress(for choice: BrowserEngineChoice) -> String {
        settings?.snapshot.browserNewTabPage?.absoluteString ?? choice.newTabURL
    }
}
