import CmuxNextTestSupport
import Foundation
@testable import CmuxNextUpdater
import Testing

/// Leo 2026-10-27: "and the whole check for updates thing, we can do it more properly to ask
/// before the download + install step, and likewise for the reboot... to make it more like how
/// it'd be in prod". On every channel (stable, NIGHTLY, the tip app, DEV) a found update asks
/// before it downloads (the update-found step: Update / Release Notes / Hide), and the downloaded
/// update asks before the relaunch (the Update Ready card: Restart to Update / Hide). Hide, or no
/// answer, never relaunches; a quit installs it only with `updates.installOnQuit` on (the nightly
/// restart policy keeps it off by default). Automatic download (`updates.downloadAutomatically`,
/// on by default since Leo 2026-11-07: "Yeah, let's do that, man. Let's get it done.") only skips
/// the first ask; the tests of the first ask turn it off.
@MainActor @Suite(.serialized) struct UpdateAsksBeforeInstallTests {
    nonisolated static let stable = UpdateBuildIdentity(bundleIdentifier: "com.cmuxterm.app", shortVersion: "0.70.0", build: "100",
                                                        minimumSystemVersion: nil, infoFeedURL: TipAppTrackTests.stableFeed, hasPublicKey: true)
    nonisolated static let nightly = TipUpdateCheckTests.nightly
    nonisolated static let tip = TipUpdateCheckTests.tip
    nonisolated static let dev = UpdateBuildIdentity(bundleIdentifier: "com.cmuxterm.app.debug.asks-before-install", shortVersion: "0.1.0", build: "100",
                                                     minimumSystemVersion: nil, infoFeedURL: "https://files-next.cmux.com/nightly-next/appcast-arm64.xml",
                                                     hasPublicKey: false)
    nonisolated static let channels = [stable, nightly, tip, dev]

    /// What the updater asked Sparkle for.
    @MainActor final class Effects {
        var downloads = 0
        var installs = 0
        var cancels = 0
    }

    /// An updater for `identity` with the given `updates.downloadAutomatically` (off by default:
    /// these tests are about the asks, which the nightly ring's default skips) or the channel's
    /// default (`optIn` nil); downloads, installs and cancels are counted.
    static func make(_ identity: UpdateBuildIdentity, optIn: Bool? = false) -> (UpdaterService, Effects) {
        let updater = UpdaterService(identity: identity, policy: ManagedUpdatePolicy { false },
                                     defaults: UserDefaults(testSuiteName: "UpdateAsksBeforeInstallTests.\(UUID().uuidString)")!,
                                     enableSparkle: false, recordsUpdates: false)
        updater.announcementsFetch = false
        updater.notesLoader = { _ in nil }
        let effects = Effects()
        updater.acceptAvailable = { _ in effects.downloads += 1; return false }
        updater.installStaged = { effects.installs += 1 }
        updater.cancelStaged = { effects.cancels += 1; return true }
        updater.preflightOverride = { nil }
        // This updater cannot relaunch the test process: the default hook quits the running app
        // (`InstalledBuildRelaunch`), so a click on the debug-driven Update Ready would run the
        // simulated relaunch (#77305) in the test runner instead of installing the staged update.
        updater.relaunchInstalledBuild = nil
        updater.configure(checkAutomatically: true, checkInterval: 3600,
                          downloadAutomatically: optIn ?? identity.track.downloadsAutomaticallyByDefault)
        updater.applyDownloadPolicy() // the driver's configure runs it; this updater has no driver
        // Not started: no fast check timer and no release push socket (their own tests cover them).
        return (updater, effects)
    }

    /// Leo 2026-11-07, on "download in the background by default, but only install when you click
    /// restart": "Yeah, let's do that, man. Let's get it done." Every channel downloads a found
    /// update by itself, and the staged update still waits for Restart to Update.
    @Test(arguments: UpdateAsksBeforeInstallTests.channels)
    func everyChannelDownloadsByDefaultAndAsksBeforeTheRelaunch(identity: UpdateBuildIdentity) async throws {
        #expect(identity.track.downloadsAutomaticallyByDefault, "\(identity.track) does not download by default")
        let (updater, effects) = Self.make(identity, optIn: nil)
        #expect(updater.automaticUpdates && updater.downloadsFoundUpdates,
                "\(identity.track) (tip \(identity.isTipBuild)) does not download found updates by default")
        updater.debugIndicatorPhase = .downloading(.starting)
        updater.debugIndicatorPhase = .ready(version: "2.0.0")
        try await Task.sleep(for: .milliseconds(50))
        #expect(effects.installs == 0, "\(identity.track): the default relaunched without a click")
        #expect(updater.readyCard != nil, "\(identity.track): the staged update did not ask before the relaunch")
        updater.installClicked()
        #expect(await eventually { effects.installs == 1 }, "\(identity.track): Restart to Update did not install")
        #expect(updater.updateClicks == 1, "\(identity.track): the update took \(updater.updateClicks) clicks")
    }

    /// On the nightly ring's default a found update stages with no click, and nothing relaunches
    /// until Restart to Update, the one click.
    @Test func aNightlyStagesByItselfAndRestartToUpdateIsTheOneClick() async throws {
        let (updater, effects) = Self.make(Self.nightly, optIn: nil)
        #expect(updater.identity.track == .nightlyNext)
        updater.debugIndicatorPhase = .checking
        updater.debugIndicatorPhase = .downloading(.starting)
        updater.debugIndicatorPhase = .ready(version: "2.0.0")
        // The gate decides as the phase moves (`syncFlowPhase` runs in the setter): an install
        // starts only from its install request, so with none the staged update waits for a click.
        #expect(!updater.flow.installRequested, "the nightly asked to install without a click")
        #expect(updater.availableButton == nil, "the nightly asked before it downloaded")
        #expect(effects.installs == 0, "the nightly relaunched without a click")
        let ready = try #require(updater.readyCard, "the staged nightly shows no Restart to Update")
        #expect(ready.buttonTitle == UpdaterStrings.restartToUpdate && !ready.isInstalling)
        updater.installClicked()
        #expect(await eventually { effects.installs == 1 }, "Restart to Update did not install")
    }

    /// Leo 2026-11-09, on a NIGHTLY update: "that update, it wasn't just the one-click automatic
    /// thing". A NIGHTLY's update is one click: a found update (the release push, the fast check)
    /// downloads and stages with no click, Restart to Update installs and relaunches, and the
    /// relaunch records one click, which the next launch logs without a flag.
    @Test func aNightlyUpdateIsOneClickFromFoundToRelaunch() async throws {
        let (updater, effects) = Self.make(Self.nightly)
        updater.frontmost = { UpdateFrontmostApp(isThisApp: true, pid: 1, bundleID: Self.nightly.bundleIdentifier) }
        updater.debugIndicatorPhase = .checking
        updater.debugIndicatorPhase = .downloading(.starting)
        updater.debugIndicatorPhase = .ready(version: "2.0.0")
        updater.syncFlowPhase()
        #expect(effects.downloads == 0 && updater.availableButton == nil, "the found update waited for a click before downloading")
        #expect(updater.updateClicks == 0)
        try await Task.sleep(for: .milliseconds(50))
        #expect(effects.installs == 0, "the staged update relaunched without Restart to Update")

        updater.installClicked()
        #expect(await eventually { effects.installs == 1 }, "Restart to Update did not install the staged update")
        updater.installingBuild = "200"
        updater.updaterWillRelaunchApplication()
        let record = try #require(updater.defaults.data(forKey: UpdateInstallCheck.key)
            .flatMap { try? JSONDecoder().decode(UpdateInstallCheck.self, from: $0) })
        #expect(record.clicks == 1, "the update took \(record.clicks ?? -1) clicks")
        #expect(UpdateInstallCheck.extraClicksLine(record) == nil)

        let relaunched = Self.relaunch(after: updater)
        #expect(relaunched.log.recent.contains("installed 200 over 100 after 1 click"))
        #expect(!relaunched.log.recent.contains { $0.hasPrefix("update needed") })
    }

    /// The detector: an update that took more than one click (downloads off: Update, then Restart
    /// to Update) is flagged at the next launch, `update needed 2 clicks`.
    @Test func anUpdateThatTookTwoClicksIsFlagged() async throws {
        let (updater, effects) = Self.make(Self.nightly, optIn: false)
        updater.frontmost = { UpdateFrontmostApp(isThisApp: true, pid: 1, bundleID: Self.nightly.bundleIdentifier) }
        updater.debugIndicatorPhase = .checking
        updater.debugIndicatorPhase = .available(version: "2.0.0")
        updater.downloadClicked()
        #expect(effects.downloads == 1)
        updater.debugIndicatorPhase = .downloading(.starting)
        updater.debugIndicatorPhase = .ready(version: "2.0.0")
        updater.installClicked()
        #expect(await eventually { effects.installs == 1 })
        updater.installingBuild = "200"
        updater.updaterWillRelaunchApplication()

        let relaunched = Self.relaunch(after: updater)
        #expect(relaunched.log.recent.contains("installed 200 over 100 after 2 clicks"))
        #expect(relaunched.log.recent.contains("update needed 2 clicks: 200 over 100 (one, Restart to Update, is the contract)"))
    }

    /// The app after the relaunch: build 200, reading the record `before` wrote.
    private static func relaunch(after before: UpdaterService) -> UpdaterService {
        let identity = UpdateBuildIdentity(bundleIdentifier: nightly.bundleIdentifier, shortVersion: nightly.shortVersion, build: "200",
                                           minimumSystemVersion: nil, infoFeedURL: nightly.infoFeedURL, hasPublicKey: true)
        return UpdaterService(identity: identity, policy: ManagedUpdatePolicy { false }, defaults: before.defaults,
                              enableSparkle: false, recordsUpdates: false)
    }

    /// Found, nobody asked (a scheduled check, the fast check, a release push): the titlebar's
    /// Update Available asks, and nothing downloads until its click.
    @Test(arguments: UpdateAsksBeforeInstallTests.channels)
    func aFoundUpdateAsksBeforeItDownloads(identity: UpdateBuildIdentity) {
        let (updater, effects) = Self.make(identity, optIn: false)
        updater.debugIndicatorPhase = .checking
        updater.debugIndicatorPhase = .available(version: "2.0.0")
        // Downloads off is Notify Only: the notice card asks, not the footer's quiet icon (cmux#66319).
        #expect(updater.card == .available(version: "2.0.0"), "\(identity.track): the found update did not ask on the card")
        #expect(updater.availableButton == nil, "\(identity.track): the found update asked twice")
        #expect(effects.downloads == 0, "\(identity.track): the found update downloaded without an answer")
        #expect(updater.readyCard == nil)
    }

    /// Check for Updates: the found update's card shows its version, Update and Release Notes, and
    /// Hide; Update downloads it with its progress, and the staged update asks before the
    /// relaunch. Only Restart to Update installs and relaunches.
    @Test(arguments: UpdateAsksBeforeInstallTests.channels)
    func checkForUpdatesAsksBeforeTheDownloadAndBeforeTheRelaunch(identity: UpdateBuildIdentity) async throws {
        let (updater, effects) = Self.make(identity, optIn: false)
        updater.send(.checkRequested)
        updater.debugIndicatorPhase = .checking
        #expect(updater.card == .checking)
        updater.debugIndicatorPhase = .available(version: "2.0.0")
        #expect(updater.card == .available(version: "2.0.0"))
        let found = try #require(updater.cardPresentation)
        #expect(found.actions == [.update, .releaseNotes] && found.dismissible, "\(identity.track): the found step offers \(found.actions)")
        #expect(effects.downloads == 0)

        // Update: the download starts and shows; nothing installs.
        updater.performCardAction(.update)
        #expect(effects.downloads == 1, "\(identity.track): Update did not download")
        #expect(!updater.flow.installRequested, "\(identity.track): Update on the found step also asked to relaunch")
        updater.debugIndicatorPhase = .downloading(UpdateTransfer(stage: .downloading, fraction: 0.5))
        #expect(updater.card == .downloading(UpdateTransfer(stage: .downloading, fraction: 0.5)), "the download shows no progress")

        // Staged: the Update Ready card asks; nothing relaunches by itself.
        updater.debugIndicatorPhase = .ready(version: "2.0.0")
        try await Task.sleep(for: .milliseconds(50))
        #expect(effects.installs == 0, "\(identity.track): the staged update relaunched without asking")
        let ready = try #require(updater.readyCard, "\(identity.track): the staged update did not ask before the relaunch")
        #expect(ready.buttonTitle == UpdaterStrings.restartToUpdate && !ready.isInstalling)
        #expect(updater.card == nil, "the notice card stayed beside the Update Ready card")

        // Restart to Update: installs and relaunches.
        updater.installClicked()
        #expect(await eventually { effects.installs == 1 }, "\(identity.track): Restart to Update did not install")
    }

    /// Later (the Update Ready card's Hide): no relaunch. A quit installs it only with
    /// `updates.installOnQuit` on; by default (the nightly restart policy) the quit cancels the
    /// pending installer and the next check offers the update again.
    @Test(arguments: UpdateAsksBeforeInstallTests.channels)
    func laterNeverRelaunches(identity: UpdateBuildIdentity) async throws {
        let (updater, effects) = Self.make(identity, optIn: false)
        updater.debugIndicatorPhase = .available(version: "2.0.0")
        updater.downloadClicked()
        updater.debugIndicatorPhase = .downloading(.starting)
        updater.debugIndicatorPhase = .ready(version: "2.0.0")
        #expect(updater.readyCard != nil)
        updater.closeUpdateCard(.hideVersion)
        #expect(updater.readyCard == nil, "Later left the Update Ready card")
        try await Task.sleep(for: .milliseconds(50))
        #expect(effects.installs == 0, "Later relaunched")
        #expect(updater.prepareForQuit() == .cancelPendingInstall, "a quit installed the update nobody asked to install")
        #expect(effects.cancels == 1)
        updater.preferences.installOnQuit = true
        #expect(updater.prepareForQuit() == .proceed, "with install on quit on, the quit does not install it")
    }

    /// Automatic download (`updates.downloadAutomatically` on) skips the first ask only: found updates
    /// download by themselves, a click on one whose download was deferred (a metered link) only
    /// downloads it, and the staged update still waits for Restart to Update.
    @Test(arguments: UpdateAsksBeforeInstallTests.channels)
    func theOptInDownloadsButStillAsksBeforeTheRelaunch(identity: UpdateBuildIdentity) async throws {
        let (updater, effects) = Self.make(identity, optIn: true)
        #expect(updater.downloadsFoundUpdates && updater.automaticUpdates, "\(identity.track): the opt-in does not download by itself")
        updater.debugIndicatorPhase = .available(version: "2.0.0")
        updater.downloadClicked()
        #expect(!updater.flow.installRequested, "\(identity.track): a click on a deferred download skipped the relaunch's ask")
        updater.debugIndicatorPhase = .downloading(.starting)
        updater.debugIndicatorPhase = .ready(version: "2.0.0")
        try await Task.sleep(for: .milliseconds(50))
        #expect(effects.installs == 0, "\(identity.track): the opted-in update relaunched without a click")
        #expect(updater.readyCard != nil, "\(identity.track): the opted-in update did not ask before the relaunch")
        updater.installClicked()
        #expect(await eventually { effects.installs == 1 }, "\(identity.track): Restart to Update did not install")
    }

    /// A repeated or late Update (pressed again while the download runs, or after it staged) never
    /// turns into Restart to Update: the staged update still asks.
    @Test func aRepeatedUpdateNeverAsksToRelaunch() async throws {
        let (updater, effects) = Self.make(Self.nightly, optIn: false)
        updater.debugIndicatorPhase = .available(version: "2.0.0")
        updater.performCardAction(.update)
        updater.debugIndicatorPhase = .downloading(.starting)
        updater.performCardAction(.update)
        UpdateSheetModel(service: updater).perform(.update)
        #expect(!updater.flow.installRequested, "a second Update during the download asked to relaunch")
        updater.debugIndicatorPhase = .ready(version: "2.0.0")
        updater.performCardAction(.update)
        try await Task.sleep(for: .milliseconds(50))
        #expect(effects.downloads == 1 && effects.installs == 0, "a repeated Update relaunched")
        #expect(updater.readyCard != nil)
    }

    /// The update sheet (no sidebar showing the cards) asks the same way: its found step offers
    /// Update, which only downloads.
    @Test func theSheetsFoundStepOnlyDownloads() {
        let (updater, effects) = Self.make(Self.nightly, optIn: false)
        #expect(UpdateSheetButton.update.title == UpdaterStrings.update && !UpdateSheetButton.update.dismisses)
        updater.debugIndicatorPhase = .available(version: "2.0.0")
        UpdateSheetModel(service: updater).perform(.update)
        #expect(effects.downloads == 1, "the sheet's Update did not download")
        #expect(!updater.flow.installRequested, "the sheet's Update also asked to relaunch")
    }

    func eventually(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        return condition()
    }
}
