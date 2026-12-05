import CmuxNextDesign

/// Back, Forward and Reload before the address field, behind Debug Settings > Browser Chrome. Off by default in both
/// address bar layouts (Lucas 2026-12-04: "make the history buttons and refresh buttons a debug setting where you can
/// toggle them back on, for now it should be off by default"; "off by default and only addable via a debug
/// setting"): a row starts with its field. The keys, the View menu and a swipe still go back, forward and reload.
nonisolated enum OmnibarNavigationButtons {
    // retry-prompt-ok: "Reload" names the browser's Reload button in a debug switch's label: no failed action to retry
    static let setting = Tunable<Bool>.toggle(
        "omnibar.navigationButtons", BrowserChromeTuning.section, "Back, Forward and Reload before the address field",
        help: "Shows Back, Forward and Reload before the address field, in both address bar layouts. Off: the row starts with the field.",
        default: false, code: "OmnibarNavigationButtons.setting")

    /// Whether a row shows the buttons. Observation-tracked: a row that reads it in its chrome's density scope follows
    /// the switch live.
    @MainActor static var shows: Bool { setting.value }
}
