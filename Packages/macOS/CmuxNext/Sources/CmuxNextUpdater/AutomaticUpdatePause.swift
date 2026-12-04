public import Foundation
import CmuxUpdater

/// The automatic updater's pause (``UpdaterService/pausesAutomaticUpdates``). Leo, 2026-11-24: "so pasuse the
/// auto updateer for now". While it holds, cmux NEXT checks, downloads and installs only on the person's click
/// (Check for Updates, Update, Restart to Update); `updates.checkAutomatically`, `updates.downloadAutomatically`
/// and `updates.installWhenIdle` keep their values and apply again once this is false.
public struct AutomaticUpdatePause {
    public init() {}
    /// The app's updater (AppServices), except in a restart loop, which still fetches its fix (LaunchRecovery).
    /// Tests build theirs unpaused unless they pass it.
    /// Off again (Lawrence, 2026-11-25: "automatic updates is broken fix"; Leo, 2026-11-27: "it was supposed to
    /// be a temp thing"): while paused the card's switch could not turn on.
    public static let app = false

    /// This launch's own arguments turn Sparkle's automatic checks off (`-SUEnableAutomaticChecks NO`, the
    /// argument domain, so only this launch sees it): the fleet's probes and captures launch NIGHTLY so
    /// (cmuxterm-hq cloud_chat_app_probe.py `SELF_UPDATE_OFF`). Sparkle alone read it, while cmux NEXT's own
    /// updater followed `updates.automatic` (NIGHTLY: Install When Idle) and, on an idle runner Mac, installed a
    /// newer NIGHTLY and quit the app under test 15-27 s after its launch (theme-live-reload runs 46492960692 and
    /// 46511429910, `quit origin=explicit(keep)`). Such a launch is paused: the person's settings keep their values.
    public static func launchTurnsOffAutomaticChecks(arguments: [String] = CommandLine.arguments) -> Bool {
        guard let at = arguments.lastIndex(of: "-" + UpdateSettings.automaticChecksKey), at + 1 < arguments.count else { return false }
        return ["no", "false", "0"].contains(arguments[at + 1].lowercased())
    }

    /// Set once ``resumeAutomaticChecks(in:)`` ran on these defaults.
    public static let resumedKey = "cmux.next.automaticUpdatePause.resumedChecks.v1"

    /// Every paused launch wrote `SUEnableAutomaticChecks = false`, which Sparkle reads at start for its launch
    /// check and schedule, before ``UpdaterService/configure`` applies `updates.checkAutomatically`. The first
    /// unpaused launch removes that `false` once (Sparkle's registered default, on, applies until the person's
    /// setting is written back), so a Mac that ran a paused build checks again by itself.
    public static func resumeAutomaticChecks(in defaults: UserDefaults) {
        guard !defaults.bool(forKey: resumedKey) else { return }
        if defaults.object(forKey: UpdateSettings.automaticChecksKey) != nil, !defaults.bool(forKey: UpdateSettings.automaticChecksKey) {
            defaults.removeObject(forKey: UpdateSettings.automaticChecksKey)
        }
        defaults.set(true, forKey: resumedKey)
    }
}
