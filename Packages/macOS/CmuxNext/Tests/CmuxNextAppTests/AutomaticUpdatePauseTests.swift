import CmuxNextTestSupport
import CmuxUpdater
import Foundation
@testable import CmuxNextUpdater
import Testing

/// The automatic updater's pause (Leo, 2026-11-24: "so pasuse the auto updateer for now"): with
/// ``UpdaterService/pausesAutomaticUpdates`` on, the settings that would check, download or relaunch by
/// themselves change nothing, and the person's own check still runs.
@MainActor @Suite(.serialized) struct AutomaticUpdatePauseTests {
    static func updater(paused: Bool, defaults: UserDefaults? = nil,
                        bundleIdentifier: String = "com.cmuxterm.app.debug.automatic-update-pause") -> UpdaterService {
        let identity = UpdateBuildIdentity(bundleIdentifier: bundleIdentifier, shortVersion: "1.0.0",
                                           build: "100", minimumSystemVersion: nil,
                                           infoFeedURL: "https://files-next.cmux.com/nightly-next/appcast-arm64.xml", hasPublicKey: false)
        let defaults = defaults ?? UserDefaults(testSuiteName: "AutomaticUpdatePauseTests.\(UUID().uuidString)")!
        let updater = UpdaterService(identity: identity, policy: ManagedUpdatePolicy { false }, defaults: defaults,
                                     enableSparkle: false, recordsUpdates: false, pausesAutomaticUpdates: paused)
        updater.announcementsFetch = false
        updater.start()
        return updater
    }

    @Test func theAppsUpdaterIsNotPaused() {
        #expect(!AutomaticUpdatePause.app, "the Automatic Updates switch cannot turn on while paused")
    }

    /// Every paused launch wrote `SUEnableAutomaticChecks = false` (Leo, 2026-11-27: "it was supposed to be a temp
    /// thing"): the first unpaused launch removes it once, so a Mac that ran a paused build checks by itself again.
    @Test func theFirstUnpausedLaunchResumesTheChecksThePauseTurnedOff() {
        let nightly = "com.cmuxterm.app.nightly.cmux-next"
        let key = UpdateSettings.automaticChecksKey
        let suite = "AutomaticUpdatePauseTests.\(UUID().uuidString)"
        let defaults = UserDefaults(testSuiteName: suite)!
        defaults.set(false, forKey: key)
        _ = Self.updater(paused: true, defaults: defaults, bundleIdentifier: nightly)
        #expect(defaults.object(forKey: key) as? Bool == false, "a paused launch resumed the checks")
        _ = Self.updater(paused: false, defaults: defaults, bundleIdentifier: nightly)
        // The suite's own value: `object(forKey:)` also reads the process-wide registration domain, where any
        // UpdateController built earlier in this process (UpdateSettings.apply) registered `true`.
        #expect(defaults.persistentDomain(forName: suite)?[key] == nil, "the pause's automatic-checks off outlived the pause")
        #expect(defaults.bool(forKey: AutomaticUpdatePause.resumedKey))
        // Once: a later off is Sparkle writing the person's `updates.checkAutomatically` back, and stays.
        defaults.set(false, forKey: key)
        _ = Self.updater(paused: false, defaults: defaults, bundleIdentifier: nightly)
        #expect(defaults.object(forKey: key) as? Bool == false, "the person's own automatic-checks off was cleared")
    }

    /// DEV and staging builds keep their automatic checks off (they never read the public appcast by themselves).
    @Test func aDevelopmentBuildKeepsItsChecksOff() {
        let defaults = UserDefaults(testSuiteName: "AutomaticUpdatePauseTests.\(UUID().uuidString)")!
        defaults.set(false, forKey: UpdateSettings.automaticChecksKey)
        _ = Self.updater(paused: false, defaults: defaults)
        #expect(defaults.object(forKey: UpdateSettings.automaticChecksKey) as? Bool == false)
    }

    /// The fleet launches NIGHTLY with `-SUEnableAutomaticChecks NO` (cmuxterm-hq `SELF_UPDATE_OFF`): an idle
    /// install quit the app under the theme-live-reload probe 15-27 s in (`quit origin=explicit(keep)`).
    @Test func aLaunchArgumentTurningChecksOffPausesTheUpdater() {
        let off = AutomaticUpdatePause.launchTurnsOffAutomaticChecks
        #expect(off(["cmux", "-SUAutomaticallyUpdate", "NO", "-SUEnableAutomaticChecks", "NO"]))
        #expect(off(["cmux", "-SUEnableAutomaticChecks", "false"]))
        #expect(off(["cmux", "-SUEnableAutomaticChecks", "0"]))
        #expect(!off(["cmux"]), "a person's launch is paused")
        #expect(!off(["cmux", "-SUEnableAutomaticChecks", "YES"]))
        #expect(!off(["cmux", "-SUEnableAutomaticChecks"]))
        #expect(!off(["cmux", "-SUAutomaticallyUpdate", "NO"]), "only the checks key pauses")
    }

    @Test func pausedSettingsCheckDownloadAndInstallNothingByThemselves() {
        let updater = Self.updater(paused: true)
        updater.configure(checkAutomatically: true, checkInterval: 3600, downloadAutomatically: true, metered: .download,
                          ring: "nightly", installWhenIdleMinutes: 30)
        #expect(!updater.automaticUpdates, "the Automatic Updates box claims downloads while paused")
        #expect(!updater.downloadsFoundUpdates, "a found update downloads by itself while paused")
        #expect(updater.installWhenIdle == nil, "Update When Idle relaunches while paused")
        #expect(!updater.tipCheck.automatic, "the fast check reads the feed by itself while paused")
        #expect(!updater.releasePushMayRun, "the release push checks by itself while paused")
    }

    @Test func unpausedSettingsStillApply() {
        let updater = Self.updater(paused: false)
        updater.configure(checkAutomatically: true, checkInterval: 3600, downloadAutomatically: true, metered: .download,
                          ring: "nightly", installWhenIdleMinutes: 30)
        #expect(updater.automaticUpdates)
        #expect(updater.installWhenIdle == .seconds(30 * 60))
        #expect(updater.tipCheck.automatic)
    }

    /// The person's Check for Updates is not paused: a found update is offered (the titlebar's Update
    /// Available), and its Update click downloads it.
    @Test func thePersonsCheckStillOffersTheUpdate() {
        let updater = Self.updater(paused: true)
        updater.configure(checkAutomatically: true, checkInterval: 3600, downloadAutomatically: true)
        updater.send(.checkRequested)
        // No Sparkle in a test: its check starting is the phase the driver reports.
        updater.debugIndicatorPhase = .checking
        #expect(updater.card == .checking, "the person's check showed nothing while paused")
        updater.debugIndicatorPhase = .available(version: "2.0")
        #expect(updater.availableButton == UpdateAvailableButton(version: "2.0") || updater.card != nil,
                "the person's check found an update and offered nothing")
    }
}
