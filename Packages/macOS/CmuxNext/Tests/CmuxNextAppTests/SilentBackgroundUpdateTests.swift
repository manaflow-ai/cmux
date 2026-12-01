import CmuxNextTestSupport
import Foundation
@testable import CmuxNextUpdater
import Testing

/// A background update check is invisible (Lawrence 2026-10-20: "if there is
/// a background check for updates, it should not be visible to the user ...
/// a bottom-left toast or card ... should only be shown if there is actually
/// an update and it has finished downloading"). A scheduled check, its
/// download, its "up to date" and its failure show nothing; only a staged
/// (downloaded and verified) update shows the one bottom-left card. A check
/// the person asks for still shows its progress and result.
@MainActor @Suite(.serialized) struct SilentBackgroundUpdateTests {
    /// A DEV build's updater: no Sparkle, no defaults of the user's. The
    /// phases come through ``UpdaterService/debugIndicatorPhase``, which feeds
    /// the gate exactly as Sparkle's flow does.
    static func updater() -> UpdaterService {
        let identity = UpdateBuildIdentity(bundleIdentifier: "com.cmuxterm.app.debug.silent-background-update", shortVersion: "1.0.0",
                                           build: "100", minimumSystemVersion: nil,
                                           infoFeedURL: "https://files-next.cmux.com/nightly-next/appcast-arm64.xml", hasPublicKey: false)
        let defaults = UserDefaults(testSuiteName: "SilentBackgroundUpdateTests.\(UUID().uuidString)")!
        let updater = UpdaterService(identity: identity, policy: ManagedUpdatePolicy { false }, defaults: defaults,
                                     enableSparkle: false, recordsUpdates: false)
        updater.announcementsFetch = false
        updater.start()
        return updater
    }

    @Test func aBackgroundCheckDownloadAndResultShowNothing() {
        let updater = Self.updater()
        for phase: UpdateIndicatorPhase in [.checking, .downloading(.starting), .downloading(UpdateTransfer(stage: .downloading, fraction: 0.4)), .note(.upToDate),
                                            .checking, .note(.checkFailed)] {
            updater.debugIndicatorPhase = phase
            #expect(updater.card == nil, "a background \(phase) showed \(String(describing: updater.card))")
            #expect(updater.readyCard == nil, "a background \(phase) showed the staged update card")
        }
    }

    @Test func aBackgroundCheckAfterTheUsersUnclosedFailureShowsNothing() {
        let updater = Self.updater()
        // The person asked; the check failed and its card stays (a failure waits for its x).
        updater.send(.checkRequested)
        updater.debugIndicatorPhase = .checking
        #expect(updater.card == .checking)
        updater.debugIndicatorPhase = .note(.checkFailed)
        #expect(updater.card == .note(.checkFailed))
        // Later the scheduled check runs by itself: the person did not ask for this one.
        updater.debugIndicatorPhase = .checking
        #expect(updater.card == nil, "the scheduled check showed \(String(describing: updater.card))")
        updater.debugIndicatorPhase = .downloading(UpdateTransfer(stage: .downloading, fraction: 0.5))
        #expect(updater.card == nil, "the scheduled download showed \(String(describing: updater.card))")
        updater.debugIndicatorPhase = .note(.checkFailed)
        #expect(updater.card == nil, "the scheduled check's failure showed \(String(describing: updater.card))")
    }

    /// Lawrence 2026-11-07 11:30pm: "i think i enabled auto updates but it was automatically
    /// downloading updates just now". A check (the person's or a scheduled one) that finds an update
    /// downloads and prepares it in the background: the checking card shows for the person's check,
    /// then the download and its preparing show no card. The staged update then asks to restart.
    /// Only a download the person started (Update, Attempt Update) shows its progress.
    @Test func anAutomaticDownloadAfterTheUsersCheckShowsNoProgressCard() {
        let updater = Self.updater()
        updater.send(.checkRequested)
        updater.debugIndicatorPhase = .checking
        #expect(updater.card == .checking)
        for phase: UpdateIndicatorPhase in [.downloading(.starting), .downloading(.downloading(received: 230_000_000, expected: 250_000_000)),
                                            .downloading(.preparing(0.5))] {
            updater.debugIndicatorPhase = phase
            #expect(updater.card == nil, "the automatic download showed \(String(describing: updater.card)) at \(phase)")
        }
        updater.debugIndicatorPhase = .ready(version: "1.0.1")
        #expect(updater.card == nil)
        #expect(updater.footerPill != nil || updater.readyCard != nil, "the staged update does not ask to restart")
    }

    @Test func aCheckThatEndsWithNothingEndsTheRequest() {
        let updater = Self.updater()
        updater.send(.checkRequested)
        updater.debugIndicatorPhase = .checking
        #expect(updater.card == .checking)
        // The check ended without a result (cancelled): the next scheduled check stays silent.
        updater.debugIndicatorPhase = .hidden
        updater.debugIndicatorPhase = .checking
        #expect(updater.card == nil, "the scheduled check showed \(String(describing: updater.card))")
    }

    @Test func theUsersCheckWhileABackgroundCheckRunsShowsItsProgressAndResultOnce() {
        let updater = Self.updater()
        updater.debugIndicatorPhase = .checking
        #expect(updater.card == nil)
        updater.send(.checkRequested)
        #expect(updater.card == .checking, "the person's check joined the running one but showed nothing")
        updater.debugIndicatorPhase = .note(.upToDate)
        #expect(updater.card == .note(.upToDate))
        updater.noteExpired()
        updater.debugIndicatorPhase = .hidden
        updater.debugIndicatorPhase = .checking
        #expect(updater.card == nil, "the next scheduled check showed \(String(describing: updater.card))")
    }

    @Test func aFoundUpdateWaitsSilentlyWhileAutomaticDownloadsAreOn() {
        let updater = Self.updater()
        updater.configure(checkAutomatically: true, checkInterval: 3600, downloadAutomatically: true)
        // Automatic downloads on, deferred (Low Data Mode, metered link): no card until it is downloaded.
        updater.debugIndicatorPhase = .available(version: "2.0")
        #expect(updater.card == nil, "a found, not yet downloaded update showed \(String(describing: updater.card))")
        updater.debugIndicatorPhase = .downloading(UpdateTransfer(stage: .downloading, fraction: 0.5))
        #expect(updater.card == nil)
        updater.debugIndicatorPhase = .ready(version: "2.0")
        #expect(updater.readyCard != nil, "the downloaded update shows no card")
        #expect(updater.readyCard?.isInstalling == false, "the staged card's button is disabled")
    }

    /// Notify Only (`updates.automatic` notify: downloads off): a found update from a check nobody
    /// asked for (scheduled, the fast check, a release push) is the notice card with its Update
    /// button, never only the footer's quiet icon, which the person never saw (cmux#66319: a newer
    /// Nightly sat found for half an hour, twice in one evening, until a manual Check for Updates).
    /// Its Update downloads it, then the staged update asks before the relaunch
    /// (``UpdateAsksBeforeInstallTests``).
    @Test func aFoundUpdateIsTheNoticeCardUnderNotifyOnly() {
        let updater = Self.updater()
        updater.configure(checkAutomatically: true, checkInterval: 3600, downloadAutomatically: false)
        updater.debugIndicatorPhase = .checking
        updater.debugIndicatorPhase = .available(version: "2.0")
        #expect(updater.card == .available(version: "2.0"), "under Notify Only the found update showed no card")
        #expect(updater.cardPresentation?.actions.contains(.update) == true, "the found update's card has no Update button")
        #expect(updater.availableButton == nil, "the found update showed both the card and the footer icon")
        updater.debugIndicatorPhase = .downloading(UpdateTransfer(stage: .downloading, fraction: 0.5))
        #expect(updater.availableButton == nil, "the button stayed while the update downloads")
    }

    /// The card follows the setting: turning Download Automatically on while an update waits
    /// leaves no Notify Only card behind, and Notify Only again brings it back.
    @Test func theFoundUpdateCardFollowsTheSetting() {
        let updater = Self.updater()
        updater.configure(checkAutomatically: true, checkInterval: 3600, downloadAutomatically: false)
        updater.debugIndicatorPhase = .available(version: "2.0")
        #expect(updater.card == .available(version: "2.0"))
        updater.foundUpdateAsksOnCard = false // what configure(downloadAutomatically: true) sets, without its download
        #expect(updater.card == nil, "the Notify Only card stayed with downloads on")
        #expect(updater.availableButton == UpdateAvailableButton(version: "2.0"), "a deferred download lost its quiet button")
        updater.configure(checkAutomatically: true, checkInterval: 3600, downloadAutomatically: false)
        #expect(updater.card == .available(version: "2.0"), "Notify Only again showed no card")
    }

    /// A version the person closed or snoozed stays hidden on the Notify Only card too.
    @Test func aClosedVersionHidesTheNotifyOnlyCard() {
        let updater = Self.updater()
        updater.configure(checkAutomatically: true, checkInterval: 3600, downloadAutomatically: false)
        updater.debugIndicatorPhase = .available(version: "2.0")
        updater.closeUpdateCard(.hideVersion)
        #expect(updater.card == nil, "a closed version's card came back")
        updater.debugIndicatorPhase = .available(version: "3.0")
        #expect(updater.card == .available(version: "3.0"), "a newer version stayed hidden")
    }

    /// Whenever found updates start downloading by themselves (the setting turned on, a metered
    /// link that cleared), the update a check found meanwhile downloads ("On: today's behaviour").
    @Test func downloadsComingOnDownloadTheFoundUpdate() {
        let updater = Self.updater()
        var accepted = 0
        updater.acceptAvailable = { _ in accepted += 1; return false }
        updater.applyDownloadPolicy()
        #expect(accepted == 0, "an update downloaded before the settings loaded")
        updater.downloadSetting = (true, .deferLowData)
        updater.applyDownloadPolicy()
        #expect(accepted == 1, "turning automatic downloads on left the found update waiting for a click")
        updater.applyDownloadPolicy()
        #expect(accepted == 1, "an unchanged policy downloaded again")
        updater.network = (constrained: true, expensive: false)
        updater.applyDownloadPolicy()
        updater.network = (constrained: false, expensive: false)
        updater.applyDownloadPolicy()
        #expect(accepted == 2, "the found update kept waiting after Low Data Mode ended")
    }

    /// Before the network monitor's first path the link counts as metered: a launch check's update
    /// waits instead of downloading on Low Data Mode, and downloads once the first path says the
    /// link is free (#39680 review F1). An update the organization requires still downloads.
    @Test func theLinkCountsAsMeteredUntilTheFirstPath() {
        let updater = Self.updater()
        var accepted = 0
        updater.acceptAvailable = { _ in accepted += 1; return false }
        updater.downloadSetting = (true, .deferLowData)
        updater.networkPending = true
        updater.applyDownloadPolicy()
        #expect(!updater.downloadsFoundUpdates && accepted == 0, "an update downloaded before the monitor said which link this is")
        updater.networkChanged(constrained: true, expensive: false)
        #expect(!updater.downloadsFoundUpdates && accepted == 0, "an update downloaded on Low Data Mode")
        updater.networkChanged(constrained: false, expensive: false)
        #expect(updater.downloadsFoundUpdates && accepted == 1, "the found update kept waiting on a free link")

        let free = Self.updater()
        free.downloadSetting = (true, .deferLowData)
        free.networkPending = true
        free.applyDownloadPolicy()
        free.networkChanged(constrained: false, expensive: false)
        #expect(free.downloadsFoundUpdates, "a first path equal to the starting state left downloads off")

        let always = Self.updater()
        always.downloadSetting = (true, .download)
        always.networkPending = true
        always.applyDownloadPolicy()
        #expect(always.downloadsFoundUpdates, "meteredNetwork download waited for the first path")
    }

    @Test func theUsersCheckShowsTheCardNotTheButton() {
        let updater = Self.updater()
        updater.configure(checkAutomatically: true, checkInterval: 3600, downloadAutomatically: false)
        updater.send(.checkRequested)
        updater.debugIndicatorPhase = .checking
        updater.debugIndicatorPhase = .available(version: "2.0")
        #expect(updater.card == .available(version: "2.0"))
        #expect(updater.availableButton == nil, "the person's check showed both the card and the titlebar button")
    }

    /// A version the person closed stays closed on the button too.
    @Test func aClosedVersionHidesTheButton() {
        let updater = Self.updater()
        updater.configure(checkAutomatically: true, checkInterval: 3600, downloadAutomatically: false)
        updater.foundUpdateAsksOnCard = false // the quiet button: a download deferred on a metered link
        updater.debugIndicatorPhase = .available(version: "2.0")
        #expect(updater.availableButton != nil)
        updater.closeUpdateCard(.hideVersion)
        #expect(updater.availableButton == nil)
    }

    /// Automatic download is on by default on every channel; the relaunch still waits for Restart to
    /// Update (Leo 2026-11-07: "Yeah, let's do that, man. Let's get it done.").
    @Test func automaticDownloadsAreOnByDefaultOnEveryChannel() {
        #expect(UpdateTrack.stable.downloadsAutomaticallyByDefault)
        #expect(UpdateTrack.rc.downloadsAutomaticallyByDefault)
        #expect(UpdateTrack.nightly.downloadsAutomaticallyByDefault)
        #expect(UpdateTrack.development.downloadsAutomaticallyByDefault)
    }

    /// `updates.status` (and `cmux version`) report whether this app downloads by itself, from its
    /// own `updates.downloadAutomatically`, not Sparkle's `SUAutomaticallyUpdate`: cmux NEXT turns
    /// that key off at every launch and the legacy NIGHTLY app shares it, so it read "false" on a
    /// NIGHTLY that downloads every build by itself (claude-pool 2026-10-26 took Leo's Mac for opted out).
    @Test func statusReportsTheAppsOwnDownloadSetting() {
        let identity = UpdateBuildIdentity(bundleIdentifier: "com.cmuxterm.app.nightly", shortVersion: "1.0.0-nightly.100",
                                           build: "100", minimumSystemVersion: nil,
                                           infoFeedURL: "https://files-next.cmux.com/nightly-next/appcast-arm64.xml", hasPublicKey: true)
        let defaults = UserDefaults(testSuiteName: "SilentBackgroundUpdateTests.\(UUID().uuidString)")!
        let updater = UpdaterService(identity: identity, policy: ManagedUpdatePolicy { false }, defaults: defaults,
                                     enableSparkle: false, recordsUpdates: false)
        #expect(updater.disabledReason == nil)
        defaults.set(false, forKey: "SUAutomaticallyUpdate")
        updater.configure(checkAutomatically: true, checkInterval: 3600, downloadAutomatically: true, metered: .download)
        updater.applyDownloadPolicy() // the driver's configure runs it; this updater has no driver
        #expect(updater.status.automaticDownloads, "a NIGHTLY that downloads by itself reported automatic downloads off")
        defaults.set(true, forKey: "SUAutomaticallyUpdate")
        updater.configure(checkAutomatically: true, checkInterval: 3600, downloadAutomatically: false, metered: .download)
        updater.applyDownloadPolicy()
        #expect(!updater.status.automaticDownloads, "an app whose downloads wait for a click reported automatic downloads on")
    }

    /// A forced `DisableAutoUpdate` keeps a waiting update waiting, whatever turns downloads on.
    @Test func aManagedDisableNeverDownloadsTheFoundUpdate() {
        let identity = UpdateBuildIdentity(bundleIdentifier: "com.cmuxterm.app.debug.silent-background-update", shortVersion: "1.0.0",
                                           build: "100", minimumSystemVersion: nil,
                                           infoFeedURL: "https://files-next.cmux.com/nightly-next/appcast-arm64.xml", hasPublicKey: false)
        let updater = UpdaterService(identity: identity, policy: ManagedUpdatePolicy { true },
                                     defaults: UserDefaults(testSuiteName: "SilentBackgroundUpdateTests.\(UUID().uuidString)")!,
                                     enableSparkle: false, recordsUpdates: false)
        var accepted = 0
        updater.acceptAvailable = { _ in accepted += 1; return false }
        updater.downloadSetting = (true, .download)
        updater.applyDownloadPolicy()
        #expect(accepted == 0, "a managed disable downloaded the found update")
    }

    /// Before the setting loads nothing downloads by itself, on any channel: a launch check's
    /// update waits until ``UpdaterService/configure`` applies the person's choice.
    @Test func nothingDownloadsUntilTheSettingLoads() {
        let updater = Self.updater()
        #expect(!updater.downloadSetting.enabled)
        #expect(!updater.downloadsFoundUpdates)
    }

    @Test func theUsersCheckStillShowsAFoundUpdate() {
        let updater = Self.updater()
        updater.configure(checkAutomatically: true, checkInterval: 3600, downloadAutomatically: true)
        updater.send(.checkRequested)
        updater.debugIndicatorPhase = .checking
        updater.debugIndicatorPhase = .available(version: "2.0")
        #expect(updater.card == .available(version: "2.0"), "the person asked and the found update showed nothing")
    }

    @Test func aBackgroundFailureWhileAnUpdateIsStagedOpensNoSheet() {
        let updater = Self.updater()
        var sheets = 0
        updater.presentUpdateUI = { sheets += 1 }
        updater.debugIndicatorPhase = .ready(version: "2.0")
        updater.debugIndicatorPhase = .note(.checkFailed)
        #expect(sheets == 0, "a failure nobody clicked for opened the update sheet")
        #expect(updater.card == nil)
    }

    @Test func aFailedInstallTheUserClickedStillOpensTheSheet() {
        let updater = Self.updater()
        var sheets = 0
        updater.presentUpdateUI = { sheets += 1 }
        updater.debugIndicatorPhase = .ready(version: "2.0")
        updater.debugIndicatorPhase = .installing
        updater.debugIndicatorPhase = .note(.checkFailed)
        #expect(sheets == 1, "the failed install ended in silence")
    }
}
