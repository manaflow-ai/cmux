import Foundation
@preconcurrency import Sparkle
import Testing
@testable import CmuxUpdater

@MainActor
@Suite struct BackgroundInstallTests {
    private let item = SUAppcastItem(dictionary: [
        "title": "cmux 0.64.17",
        "pubDate": "Wed, 25 Mar 2026 12:00:00 +0000",
        "enclosure": [
            "url": "https://example.com/cmux.zip",
            "length": "1024",
            "sparkle:version": "0.64.17",
            "sparkle:shortVersionString": "0.64.17",
        ],
    ])!

    private func find(_ harness: Harness, into box: ChoiceBox) {
        // Sparkle owns this state, but UpdateDriver only needs the appcast item and reply here.
        let sparkleState = unsafeBitCast(NSNull(), to: SPUUserUpdateState.self)
        harness.controller.driver.showUpdateFound(with: item, state: sparkleState, reply: { choice in
            MainActor.assumeIsolated { box.choice = choice }
        })
    }

    private func ready(_ harness: Harness, into box: ChoiceBox) {
        harness.controller.driver.showReady(toInstallAndRelaunch: { choice in
            MainActor.assumeIsolated { box.choice = choice }
        })
    }

    /// Pumps the cooperative pool until `condition` holds (the controller's reactions run as
    /// main-actor tasks).
    private func waitUntil(_ what: String,
                           sourceLocation: SourceLocation = #_sourceLocation,
                           _ condition: () -> Bool) async {
        for _ in 0..<20_000 where !condition() {
            await Task.yield()
        }
        #expect(condition(), "timed out waiting for \(what)", sourceLocation: sourceLocation)
    }

    private func persisted(_ harness: Harness) -> NSDictionary {
        (harness.defaults.persistentDomain(forName: harness.suiteName) ?? [:]) as NSDictionary
    }

    @Test func offByDefaultKeepsThePromptFlowAndDefaults() {
        let harness = Harness()
        let before = persisted(harness)
        #expect(harness.controller.installsUpdatesInBackground == false)

        let found = ChoiceBox()
        find(harness, into: found)
        guard case .updateAvailable(let available) = harness.model.state else {
            Issue.record("expected the Update Available prompt, got \(harness.model.state)")
            return
        }
        #expect(found.choice == nil)
        #expect(available.reply.isConsumed == false)

        let readyBox = ChoiceBox()
        ready(harness, into: readyBox)
        #expect(readyBox.choice == .install)
        #expect(harness.controller.stagedUpdate == nil)
        #expect(persisted(harness) == before)
    }

    @Test func backgroundModeDownloadsAFoundUpdateWithoutPrompting() {
        let harness = Harness()
        harness.controller.installsUpdatesInBackground = true

        let found = ChoiceBox()
        find(harness, into: found)

        #expect(found.choice == .install)
        if case .updateAvailable = harness.model.state {
            Issue.record("background mode must not surface the Update Available prompt")
        }
    }

    /// An app this account cannot replace by itself (its folder read-only here; another owner on
    /// a fleet host) needs an administrator's password, which Sparkle's installer launcher asks for on the
    /// main thread when the update is extracted. On a fleet host (2026-11-28) a NIGHTLY copy accepted a found
    /// update in the background, and its main thread waited on that dialog from 10:07:17 until the
    /// session died at 11:01:54: the logout's quit Apple event went unanswered ("Unresponsive
    /// Application") and the macOS update was not installed. Background mode never asks anything, so
    /// such an update waits for a click (a person is there to answer) and nothing downloads by itself.
    @Test(.enabled(if: geteuid() != 0, "root may write any folder"))
    func anUpdateWhoseInstallNeedsAPasswordWaitsForAClick() throws {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "cmux-updater-read-only-\(UUID().uuidString)", directoryHint: .isDirectory)
        let app = folder.appending(path: "cmux NIGHTLY.app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
            try? FileManager.default.removeItem(at: folder)
        }
        // The same answer as Sparkle's installer launcher: Sparkle's own check runs (a Sparkle that stops
        // exporting it fails here), and the file-system rule behind it agrees, here and for an owned app.
        #expect(UpdateInstallAuthorization.usesSparkleCheck, "the loaded Sparkle no longer exports SPUSystemNeedsAuthorizationAccessForBundlePath")
        #expect(UpdateInstallAuthorization.needsPassword(bundle: app))
        #expect(UpdateInstallAuthorization.ruleNeedsPassword(bundle: app))
        #expect(!UpdateInstallAuthorization.needsPassword(bundle: Harness.ownedAppBundle.bundleURL))
        #expect(!UpdateInstallAuthorization.ruleNeedsPassword(bundle: Harness.ownedAppBundle.bundleURL))
        let harness = Harness(hostBundle: try #require(Bundle(url: app)))
        harness.controller.installsUpdatesInBackground = true
        #expect(harness.controller.installNeedsPassword)

        let found = ChoiceBox()
        find(harness, into: found)

        #expect(found.choice == nil, "the update was accepted for a background download that needs a password to install")
        guard case .updateAvailable(let available) = harness.model.state else {
            Issue.record("expected the update to wait for a click, got \(harness.model.state)")
            return
        }
        #expect(available.reply.isConsumed == false)
        // Downloads coming on later (the settings loaded, a pulled build) do not download it either.
        #expect(harness.controller.acceptAvailableUpdate(byPerson: false), "an automatic accept did not say the update waits for a click")
        #expect(found.choice == nil, "an automatic accept downloaded an update that needs a password to install")
        harness.controller.acceptAvailableUpdate(byPerson: true)
        #expect(found.choice == .install, "a click must still install it (the person answers the password dialog)")
    }

    /// Background mode owns the staged installer so the app can replace it when a newer feed
    /// item arrives. A persisted Sparkle silent-install preference would bypass that replacement
    /// path and make Restart to Update install an older build first.
    @Test func backgroundModeDisablesSparkleSilentInstallPath() {
        let harness = Harness(automaticDownloads: true)
        #expect(harness.defaults.bool(forKey: UpdateSettings.automaticallyUpdateKey))
        harness.controller.installsUpdatesInBackground = true
        #expect(!harness.defaults.bool(forKey: UpdateSettings.automaticallyUpdateKey))
    }

    /// cmux NEXT shares this defaults domain with the classic NIGHTLY app. Enabling the app-owned
    /// path leaves the shared preference on for the classic app's automatic-update behavior.
    @Test func aSharedDefaultsHostCanKeepAutomaticUpdatePreference() {
        let harness = Harness(automaticDownloads: true)
        harness.controller.disablesSparkleSilentStagingPreference = false
        harness.controller.installsUpdatesInBackground = true
        #expect(harness.defaults.bool(forKey: UpdateSettings.automaticallyUpdateKey))
    }

    /// A build the host refuses (cmux NEXT: a pulled build) is never downloaded, offered or
    /// accepted: background mode does not accept it, the prompt flow does not show it, and a
    /// prompt that waits when the host comes to refuse it is not downloaded.
    @Test func aRefusedBuildIsNeitherDownloadedNorOffered() {
        let background = Harness()
        background.controller.installsUpdatesInBackground = true
        background.controller.refusesUpdate = { $0 == "0.64.17" }
        let dropped = ChoiceBox()
        find(background, into: dropped)
        #expect(dropped.choice == .dismiss, "refused build 0.64.17 was downloaded")
        #expect(background.model.state.isIdle, "refused build 0.64.17 left \(background.model.state)")

        let prompt = Harness()
        prompt.controller.installsUpdatesInBackground = true
        prompt.controller.downloadsUpdatesInBackground = false
        let waiting = ChoiceBox()
        find(prompt, into: waiting)
        guard case .updateAvailable = prompt.model.state else {
            Issue.record("expected the update to wait for a click, got \(prompt.model.state)")
            return
        }
        prompt.controller.refusesUpdate = { $0 == "0.64.17" }
        prompt.controller.acceptAvailableUpdate(byPerson: true)
        #expect(waiting.choice != .install, "refused build 0.64.17 was downloaded on accept")
    }

    @Test func backgroundModeSkipsThePromptForAUserInitiatedCheckToo() {
        let harness = Harness()
        harness.controller.installsUpdatesInBackground = true
        harness.controller.driver.showUserInitiatedUpdateCheck(cancellation: {})

        let found = ChoiceBox()
        find(harness, into: found)

        #expect(found.choice == .install)
        if case .updateAvailable = harness.model.state {
            Issue.record("a manual check must not surface the Update Available prompt in background mode")
        }
    }

    @Test func backgroundModeHoldsTheReadyUpdateUntilTheUserInstalls() {
        let harness = Harness()
        harness.controller.installsUpdatesInBackground = true
        find(harness, into: ChoiceBox())

        let readyBox = ChoiceBox()
        ready(harness, into: readyBox)

        #expect(readyBox.choice == nil)
        #expect(harness.controller.stagedUpdate?.displayVersionString == "0.64.17")
        guard case .installing(let installing) = harness.model.state else {
            Issue.record("expected the staged ready state, got \(harness.model.state)")
            return
        }
        #expect(installing.isAutoUpdate)

        harness.controller.installStagedUpdate()
        #expect(readyBox.choice == .install)
        #expect(harness.controller.stagedUpdate == nil)

        readyBox.choice = nil
        harness.controller.installStagedUpdate()
        #expect(readyBox.choice == nil)
    }

    /// Lawrence 2026-10-23 ("dyt we can just remove this"): a nightly's idle install held for
    /// 9 busy agents and 5 commands showed a "Waiting to Relaunch" card. The hold now shows as the
    /// staged update, so the person's click on it is an install they asked for: it relaunches at
    /// once instead of failing as "install clicked with no staged update".
    @Test func aClickOnAnIdleInstallHeldForBusyWorkRelaunchesNow() {
        let harness = Harness()
        let host = HeldBlockersHost()
        harness.controller.driver.actionDelegate = host
        let installs = CallCounterBox()
        harness.controller.driver.relaunchIsAutomatic = true
        #expect(harness.controller.driver.handleShouldPostponeRelaunch(item: item, installHandler: { installs.count += 1 }))
        #expect(harness.controller.driver.relaunchGate.isWaiting)
        #expect(harness.controller.stagedUpdate?.displayVersionString == "0.64.17",
                "the held update has no version, so the rail hides it and nothing can relaunch it")

        harness.controller.installStagedUpdate()

        #expect(installs.count == 1, "the click did not relaunch the held install")
        #expect(!harness.controller.driver.relaunchGate.isWaiting)
        if case .error = harness.model.state {
            Issue.record("the click on a held install became an error: \(harness.model.state)")
        }
    }

    @Test func aClickDuringTheDownloadInstallsAsSoonAsItIsReady() {
        let harness = Harness()
        harness.controller.installsUpdatesInBackground = true
        find(harness, into: ChoiceBox())
        harness.controller.installWhenStaged()

        let readyBox = ChoiceBox()
        ready(harness, into: readyBox)

        #expect(readyBox.choice == .install)
        #expect(harness.controller.stagedUpdate == nil)
    }

    @Test func aClickThatFindsNothingDoesNotInstallALaterDownload() {
        let harness = Harness()
        harness.controller.installsUpdatesInBackground = true
        harness.controller.installWhenStaged()
        harness.controller.driver.showUpdateNotFoundWithError(NSError(domain: "test", code: 0), acknowledgement: {})

        find(harness, into: ChoiceBox())
        let readyBox = ChoiceBox()
        ready(harness, into: readyBox)

        #expect(readyBox.choice == nil)
        #expect(harness.controller.stagedUpdate != nil)
    }

    /// The controller ends an install attempt itself ("Updater is still starting", the install
    /// watchdog) without going through the driver; a later download must still wait for a click.
    @Test func aControllerSideErrorDropsAClickToInstallWhenReady() async {
        let harness = Harness()
        harness.controller.installsUpdatesInBackground = true
        harness.controller.installWhenStaged()
        harness.model.setState(.error(.init(error: NSError(domain: "test", code: 1), retry: {}, dismiss: {})))
        for _ in 0..<20_000 where harness.controller.driver.installsWhenStaged { await Task.yield() }

        find(harness, into: ChoiceBox())
        let readyBox = ChoiceBox()
        ready(harness, into: readyBox)

        #expect(readyBox.choice == nil)
        #expect(harness.controller.stagedUpdate != nil)
    }

    @Test func cancellingOrReplacingACheckInvalidatesThePendingAppcast() async {
        for replace in [false, true] {
            let harness = Harness()
            harness.controller.installsUpdatesInBackground = true
            harness.controller.driver.showUserInitiatedUpdateCheck(cancellation: {})
            let (gate, release) = AsyncStream<Void>.makeStream()
            var prepared = false
            harness.controller.prepareUpdate = {
                for await _ in gate {}
                prepared = true
            }
            let found = ChoiceBox()
            find(harness, into: found)
            if replace {
                harness.controller.driver.replaceActiveState(with: .idle)
            } else {
                harness.model.state.cancel()
            }
            release.finish()
            await waitUntil("the cancelled policy read") { prepared }
            #expect(found.choice == .dismiss, "the cancelled check accepted its old appcast")
            #expect(harness.model.state.isIdle, "the old appcast resurrected a cancelled check")
            #expect(harness.controller.stagedUpdate == nil)
        }
    }

    @Test func thePulledListReadFinishesBeforeAFastAppcastItemIsAccepted() async {
        let harness = Harness()
        harness.controller.installsUpdatesInBackground = true
        let (gate, release) = AsyncStream<Void>.makeStream()
        var pulled = false
        harness.controller.prepareUpdate = {
            for await _ in gate {}
            pulled = true
        }
        harness.controller.refusesUpdate = { _ in pulled }
        let found = ChoiceBox()
        find(harness, into: found)
        #expect(found.choice == nil, "the appcast was accepted before the pulled list finished")
        release.finish()
        await waitUntil("the refusal after the pulled list") { found.choice == .dismiss }
        #expect(harness.model.state.isIdle)
        #expect(harness.controller.stagedUpdate == nil)
    }

    @Test func backgroundModeWritesNothingToDefaults() {
        let harness = Harness()
        let before = persisted(harness)
        harness.controller.installsUpdatesInBackground = true
        find(harness, into: ChoiceBox())
        ready(harness, into: ChoiceBox())
        harness.controller.installStagedUpdate()
        #expect(persisted(harness) == before)
    }

    /// `updates.installOnQuit` off (cmux-next): a quit cancels the held
    /// installer with Sparkle's Skip reply on the ready-to-install prompt,
    /// which cancels the installer without recording a skipped version, so
    /// the next check offers the update again.
    @Test func cancellingAStagedUpdateRepliesSkipOnceAndClearsIt() {
        let harness = Harness()
        harness.controller.installsUpdatesInBackground = true
        find(harness, into: ChoiceBox())
        let readyBox = ChoiceBox()
        ready(harness, into: readyBox)
        #expect(harness.controller.stagedUpdate != nil)

        harness.controller.cancelStagedUpdate()
        #expect(readyBox.choice == .skip)
        #expect(harness.controller.stagedUpdate == nil)

        readyBox.choice = nil
        harness.controller.cancelStagedUpdate()
        harness.controller.installStagedUpdate()
        #expect(readyBox.choice == nil)
    }

    /// `updates.downloadAutomatically` off: a found update waits as the
    /// prompt; the user's click downloads it and it stages like a
    /// background download (the host installs it).
    @Test func withDownloadsOffAFoundUpdateWaitsForTheClick() {
        let harness = Harness()
        harness.controller.installsUpdatesInBackground = true
        harness.controller.downloadsUpdatesInBackground = false
        let found = ChoiceBox()
        find(harness, into: found)
        #expect(found.choice == nil)
        guard case .updateAvailable = harness.model.state else {
            Issue.record("expected the waiting prompt, got \(harness.model.state)")
            return
        }
        harness.controller.acceptAvailableUpdate(byPerson: true)
        #expect(found.choice == .install)
        let readyBox = ChoiceBox()
        ready(harness, into: readyBox)
        #expect(readyBox.choice == nil)
        #expect(harness.controller.stagedUpdate?.displayVersionString == "0.64.17")
    }

    /// `updates.downloadAutomatically` off (or a metered network) and the user
    /// clicks Install Update: the controller runs a fresh check and answers
    /// Sparkle's update-found prompt itself. The build that download stages is
    /// the one the user asked for, so it must be known; a staged update of
    /// unknown version is one the host hides and (before #22874's review fix)
    /// cancelled, dropping a newer build the user had just asked for.
    @Test func anInstallClickWithDownloadsOffStagesTheBuildItFound() async {
        let harness = Harness()
        harness.controller.installsUpdatesInBackground = true
        harness.controller.downloadsUpdatesInBackground = false

        harness.controller.attemptUpdate()
        await waitUntil("the fresh check") { harness.updater.checkForUpdatesCallCount == 1 }
        harness.controller.driver.showUserInitiatedUpdateCheck(cancellation: {})
        let found = ChoiceBox()
        find(harness, into: found)
        await waitUntil("the install reply") { found.choice == .install }
        harness.controller.driver.showDownloadInitiated(cancellation: {})

        let readyBox = ChoiceBox()
        ready(harness, into: readyBox)
        #expect(readyBox.choice == nil, "the staged update was answered before the user installed it")
        #expect(harness.controller.stagedUpdate?.versionString == "0.64.17",
                "the build the Install click downloaded staged with no item: the host cannot tell it is newer")

        harness.controller.installStagedUpdate()
        #expect(readyBox.choice == .install)
    }

    /// A test feed (cmux-next NIGHTLY/DEV, "Use Test Update Feed") replaces the baked feed for
    /// every check; clearing it returns to the baked feed. Signatures are unchanged.
    @Test func aFeedOverrideReplacesTheBakedFeed() {
        let harness = Harness()
        let baked = harness.controller.driver.resolvedFeedURL()
        harness.controller.feedOverride = "https://example.com/test/appcast.xml"
        #expect(harness.controller.driver.resolvedFeedURL() == "https://example.com/test/appcast.xml")
        harness.controller.feedOverride = nil
        #expect(harness.controller.driver.resolvedFeedURL() == baked)
    }

    /// After a rollback, the build rolled back from (and anything older) is not offered
    /// again; a newer build is offered, and installs only on the person's click.
    @Test func skippedBuildsAreNotOfferedAgain() {
        // The host asks before installing while the build the person rolled back to runs.
        let harness = Harness()
        harness.controller.installsUpdatesInBackground = true
        harness.controller.skipsBuildsThrough = "0.64.17"
        harness.controller.asksBeforeInstalling = true
        let found = ChoiceBox()
        find(harness, into: found)
        #expect(found.choice == .dismiss)
        #expect(harness.controller.stagedUpdate == nil)

        harness.controller.skipsBuildsThrough = "0.64.16"
        let newer = ChoiceBox()
        find(harness, into: newer)
        guard case .updateAvailable = harness.model.state else {
            Issue.record("after a rollback a newer build must wait for a click, got \(harness.model.state)")
            return
        }
        #expect(newer.choice == nil, "a newer build installed by itself after a rollback")
        harness.controller.acceptAvailableUpdate(byPerson: true)
        #expect(newer.choice == .install)

        // Without the hold (the person installed another build since), it installs as set.
        let held = Harness()
        held.controller.installsUpdatesInBackground = true
        held.controller.skipsBuildsThrough = "0.64.16"
        let free = ChoiceBox()
        find(held, into: free)
        #expect(free.choice == .install)
    }
}

/// Host that answers whether it quits and reopens itself for an automatic install.
@MainActor
private final class ReopeningHost: UpdateActionDelegate {
    var reopens: Bool
    var asked: [String] = []
    /// Whether a click's install reopens too (an app launched in a custom home).
    var clickReopens = false
    var clickAsked: [String] = []
    /// Whether Sparkle's own relaunch would leave the launch home (an app launched in a custom home).
    var leavesHome = false
    init(reopens: Bool) { self.reopens = reopens }
    func updaterSparkleRelaunchLeavesLaunchHome() -> Bool { leavesHome }
    func updaterRequestsRetryCheckForUpdates() {}
    func updaterWillRelaunchApplication() {}
    func updaterRelaunchBlockers() -> UpdateRelaunchBlockers { .empty }
    func updaterQuitsForAutomaticInstall(build: String) -> Bool {
        asked.append(build)
        return reopens
    }
    func updaterQuitsForInstall(build: String) -> Bool {
        clickAsked.append(build)
        return clickReopens
    }
}

/// An automatic install whose host reopens itself never answers Sparkle's ready reply (Sparkle
/// installs as the app exits, with no relaunch through LaunchServices); a click, or a host that
/// does not reopen, installs and relaunches through Sparkle as before.
@MainActor
@Suite struct AutomaticInstallReopenTests {
    private let item = SUAppcastItem(dictionary: [
        "title": "cmux 0.64.17",
        "pubDate": "Wed, 25 Mar 2026 12:00:00 +0000",
        "enclosure": ["url": "https://example.com/cmux.zip", "length": "1024",
                      "sparkle:version": "0.64.17", "sparkle:shortVersionString": "0.64.17"],
    ])!

    private func stage(_ harness: Harness, host: ReopeningHost, automatic: Bool) -> ChoiceBox {
        let driver = harness.controller.driver
        driver.actionDelegate = host
        harness.controller.installsUpdatesInBackground = true
        harness.controller.holdsUserInstalls = false
        harness.controller.installsUpdatesWhenIdle = automatic
        let sparkleState = unsafeBitCast(NSNull(), to: SPUUserUpdateState.self)
        driver.showUpdateFound(with: item, state: sparkleState, reply: { _ in })
        let ready = ChoiceBox()
        driver.showReady(toInstallAndRelaunch: { choice in MainActor.assumeIsolated { ready.choice = choice } })
        return ready
    }

    @Test func aHostThatReopensLeavesTheReplyForTheQuit() {
        let harness = Harness()
        let host = ReopeningHost(reopens: true)
        let ready = stage(harness, host: host, automatic: true)
        #expect(host.asked == ["0.64.17"])
        #expect(ready.choice == nil, "Sparkle must not relaunch: it installs as the app exits")
        // While the quit waits (the host's moment hold) the update shows as staged, so a click installs it.
        #expect(harness.controller.stagedUpdate?.versionString == "0.64.17")
        #expect(!harness.controller.driver.relaunchIsAutomatic)

        // The quit was refused: the update is staged again (Sparkle's reply still held), once.
        harness.controller.restageAfterDeclinedQuit()
        #expect(ready.choice == nil, "a refused quit never relaunches through Sparkle (that activates)")
        #expect(harness.controller.stagedUpdate?.versionString == "0.64.17")
        guard case .installing(let staged) = harness.model.state, staged.isAutoUpdate else {
            Issue.record("expected the staged state, got \(harness.model.state)")
            return
        }
        harness.controller.restageAfterDeclinedQuit()
        // The user's click then installs and relaunches through Sparkle.
        harness.controller.installStagedUpdate()
        #expect(ready.choice == .install)
        #expect(host.asked == ["0.64.17"], "a click never asks the host to reopen")
    }

    /// The user came into the app before the quit: Sparkle installs and relaunches, once.
    @Test func aHeldInstallRelaunchesThroughSparkleWhenTheUserComesIn() {
        let harness = Harness()
        let host = ReopeningHost(reopens: true)
        let ready = stage(harness, host: host, automatic: true)
        #expect(ready.choice == nil)
        harness.controller.relaunchHeldInstallThroughSparkle()
        #expect(ready.choice == .install)
        ready.choice = nil
        harness.controller.relaunchHeldInstallThroughSparkle()
        harness.controller.restageAfterDeclinedQuit()
        #expect(ready.choice == nil, "once")
        #expect(harness.controller.stagedUpdate == nil)
    }

    /// cmuxterm-hq#40488: in an app launched in a custom home no path hands the install to Sparkle
    /// to relaunch (LaunchServices would start the new build with launchd's HOME). A click while the
    /// app waits to quit for an automatic install, and the user coming into the app, both used to.
    @Test func noInstallRelaunchesThroughSparkleInACustomHome() {
        let harness = Harness()
        let host = ReopeningHost(reopens: true)
        host.leavesHome = true
        let ready = stage(harness, host: host, automatic: true)
        #expect(ready.choice == nil)
        harness.controller.installStagedUpdate()
        #expect(ready.choice == nil, "a click while the quit waits must not relaunch through Sparkle")
        harness.controller.relaunchHeldInstallThroughSparkle()
        #expect(ready.choice == nil, "the user coming in must not relaunch through Sparkle")
        #expect(harness.controller.stagedUpdate?.versionString == "0.64.17", "the update waits for a click that reopens in the home")
    }

    @Test func aHostThatDoesNotReopenRelaunchesThroughSparkle() {
        let harness = Harness()
        let host = ReopeningHost(reopens: false)
        let ready = stage(harness, host: host, automatic: true)
        #expect(host.asked == ["0.64.17"])
        #expect(ready.choice == .install)
    }

    @Test func aClickNeverAsksTheHostToReopen() {
        let harness = Harness()
        let host = ReopeningHost(reopens: true)
        let ready = stage(harness, host: host, automatic: false)
        harness.controller.installStagedUpdate()
        #expect(host.asked.isEmpty)
        #expect(ready.choice == .install, "a clicked install relaunches through Sparkle, which activates")
    }

    /// A click in an app launched in a custom home (`cmux settings install-available-update` in the
    /// release rollback drill): the host reopens itself in that home, so Sparkle's reply stays
    /// unanswered (its LaunchServices relaunch would start the new build in the account's home);
    /// a refused quit stages the update again.
    @Test func aClickInACustomHomeLeavesTheReplyForTheHostsReopen() {
        let harness = Harness()
        let host = ReopeningHost(reopens: false)
        host.clickReopens = true
        let ready = stage(harness, host: host, automatic: false)
        harness.controller.installStagedUpdate()
        #expect(host.asked.isEmpty, "a click is not an automatic install")
        #expect(host.clickAsked == ["0.64.17"])
        #expect(ready.choice == nil, "Sparkle must not relaunch: it installs as the app exits")
        #expect(harness.controller.waitsToQuitForInstall)
        harness.controller.commitQuitInstall()
        harness.controller.restageAfterDeclinedQuit()
        #expect(ready.choice == nil)
        #expect(harness.controller.stagedUpdate?.versionString == "0.64.17")
    }

    /// Leo 2026-11-29: "restart to update is sometimes unresponsive/i click and it doesnt seem to do
    /// anything". The app committed to quit for an automatic install and the quit never came: every
    /// click returned "it reopens updated" and nothing happened. The first click still lets the quit
    /// run; a repeat click installs and relaunches through Sparkle at once.
    @Test func aRepeatClickWhileACommittedQuitStallsRelaunchesThroughSparkle() {
        let harness = Harness()
        let host = ReopeningHost(reopens: true)
        let ready = stage(harness, host: host, automatic: true)
        harness.controller.commitQuitInstall()
        harness.controller.installStagedUpdate()
        #expect(ready.choice == nil, "the first click stays with the quit in progress")
        harness.controller.installStagedUpdate()
        #expect(ready.choice == .install, "a repeat click while the committed quit stalls did nothing")
        #expect(!harness.controller.waitsToQuitForInstall)
    }

    @Test func aHostWithTheRelaunchGateIsNotAsked() {
        let harness = Harness()
        let host = ReopeningHost(reopens: true)
        let driver = harness.controller.driver
        driver.actionDelegate = host
        harness.controller.installsUpdatesInBackground = true
        harness.controller.installsUpdatesWhenIdle = true
        let sparkleState = unsafeBitCast(NSNull(), to: SPUUserUpdateState.self)
        driver.showUpdateFound(with: item, state: sparkleState, reply: { _ in })
        let ready = ChoiceBox()
        driver.showReady(toInstallAndRelaunch: { choice in MainActor.assumeIsolated { ready.choice = choice } })
        #expect(host.asked.isEmpty)
        #expect(host.clickAsked.isEmpty)
        #expect(ready.choice == .install)
    }
}

/// Host that reports busy agents and running commands, as the nightly did when the card showed.
@MainActor
private final class HeldBlockersHost: UpdateActionDelegate {
    func updaterRequestsRetryCheckForUpdates() {}
    func updaterPrepareAutomaticInstall() -> Bool { true }
    func updaterWillRelaunchApplication() {}
    func updaterRelaunchBlockers() -> UpdateRelaunchBlockers {
        UpdateRelaunchBlockers(busyAgentCount: 9, runningCommandCount: 5)
    }
}

private final class CallCounterBox: @unchecked Sendable {
    var count = 0
}
