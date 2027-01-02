import Foundation

/// Localized update strings (Resources/Localizable.xcstrings, en + ja).
/// Versions, build numbers and URLs are format arguments.
nonisolated enum UpdaterStrings {
    static func text(_ key: StaticString, _ value: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: value, bundle: .localizedModule)
    }

    static func format(_ key: StaticString, _ value: String.LocalizationValue, _ arguments: any CVarArg...) -> String {
        String(format: text(key, value), arguments: arguments)
    }

    // Titles
    static var checking: String { text("updater.title.checking", "Checking for Updates…") }
    static var upToDate: String { text("updater.title.upToDate", "cmux Is Up to Date") }
    static var newerThanLatest: String { text("updater.title.newerThanLatest", "Newer Than Latest Release") }
    static func available(_ version: String) -> String { format("updater.title.available", "cmux %@ Is Available", version) }
    static var availableNoVersion: String { text("updater.title.availableNoVersion", "An Update Is Available") }
    static func needsNewerMacOS(_ version: String) -> String { format("updater.title.needsNewerMacOS", "Update Needs macOS %@", version) }
    static var checkFailed: String { text("updater.title.checkFailed", "Couldn't Check for Updates") }
    static var updateFailed: String { text("updater.title.updateFailed", "Update Failed") }
    static var downloadManually: String { text("updater.button.downloadManually", "Download Manually") }
    static func preflightFolder(_ folder: String) -> String {
        format("updater.preflight.folder", "cmux can't replace itself in %@. Move cmux to Applications, or download the update manually.", folder)
    }
    static var preflightMissing: String {
        text("updater.preflight.missing", "The downloaded update is no longer there. Check for updates again, or download the update manually.")
    }
    static var preflightSpace: String {
        text("updater.preflight.space", "There isn't enough free disk space to install the update. Free some space, or download the update manually.")
    }
    // An install that left the old build running (``UpdateInstallFailure``)
    static var installFailedTitle: String { text("updater.installFailed.title", "Update Didn't Install") }
    // retry-prompt-ok: installs the update again: downloads and replaces the app's binaries
    static var tryAgain: String { text("updater.card.tryAgain", "Try Again") }
    static var installFailedTranslocatedShort: String {
        text("updater.installFailed.translocated.short", "cmux runs from a read-only copy")
    }
    static var installFailedTranslocated: String {
        // retry-prompt-ok: an update install that replaces binaries; moving cmux is the person's step
        text("updater.installFailed.translocated", "cmux can't update itself from a read-only copy. Move cmux to Applications, open it from there, and try again.")
    }
    static var installFailedFolderShort: String { text("updater.installFailed.folder.short", "cmux can't replace itself here") }
    static func installFailedFolder(_ folder: String) -> String {
        format("updater.installFailed.folder", "The installer couldn't replace cmux in %@. Move cmux to Applications, or download the update manually.", folder)
    }
    static var installFailedSpaceShort: String { text("updater.installFailed.space.short", "Not enough free disk space") }
    static var installFailedSpace: String {
        // retry-prompt-ok: an update install that replaces binaries; freeing space is the person's step
        text("updater.installFailed.space", "There wasn't enough free disk space to install the update. Free some space and try again, or download the update manually.")
    }
    static var installFailedUnknownShort: String { text("updater.installFailed.unknown.short", "The installer kept this version") }
    static var installFailedUnknown: String {
        // retry-prompt-ok: an update install that replaces binaries and relaunches
        text("updater.installFailed.unknown", "The installer kept this version of cmux and gave no reason. Try again, or download the update manually.")
    }
    static var managed: String { text("updater.title.managed", "Updates Are Managed") }
    static func managedChannel(_ channel: String) -> String {
        format("updater.managed.channel", "Your organization keeps this Mac on the %@ channel.", channel)
    }
    static func updateRequired(_ version: String) -> String {
        format("updater.required", "Your organization requires cmux %@ or newer.", version)
    }
    static var startingDownload: String { text("updater.title.startingDownload", "Starting Download…") }
    static var downloading: String { text("updater.title.downloading", "Downloading Update") }
    static var preparing: String { text("updater.title.preparing", "Preparing Update") }
    static var installing: String { text("updater.title.installing", "Installing…") }
    static var readyToInstall: String { text("updater.title.readyToInstall", "Update Ready") }
    static var updateAvailableButton: String { text("updater.button.updateAvailable", "Update Available: Click to Download") }
    static func updateAvailableNamed(_ version: String) -> String {
        format("updater.button.updateAvailableNamed", "Update Available (%@): Click to Download", version)
    }
    static var updateAvailableRestarts: String { text("updater.button.updateAvailableRestarts", "Update Available: Click to Update and Restart") }
    static func updateAvailableRestartsNamed(_ version: String) -> String {
        format("updater.button.updateAvailableRestartsNamed", "Update Available (%@): Click to Update and Restart", version)
    }

    // Rollback
    static var rollbackNothingKept: String { text("updater.rollback.nothingKept", "No previous version is kept on this Mac.") }
    static func rollbackPredates(_ version: String) -> String {
        format("updater.rollback.predates", "cmux %@ is too old to tell whether it reads your data, so cmux didn't roll back.", version)
    }
    static func rollbackStoreTooNew(_ version: String, _ store: String) -> String {
        format("updater.rollback.storeTooNew", "cmux %1$@ can't read your %2$@ data, so rolling back would lose it.", version, store)
    }
    static func rollbackUnknownStore(_ version: String, _ store: String) -> String {
        format("updater.rollback.unknownStore", "cmux %1$@ does not know your %2$@ data. Rolling back would hide it.", version, store)
    }
    static func rollbackSignature(_ version: String) -> String {
        format("updater.rollback.signature", "The kept cmux %@ is not signed by the cmux team, so it will not run.", version)
    }

    static var rollbackBusy: String {
        text("updater.rollback.busy", "Another build switch is already running. Wait for it to finish.")
    }

    static var rollbackStoresUnknown: String {
        text("updater.rollback.storesUnknown", "cmux can't tell whether the previous version reads your data, so it didn't roll back.")
    }
    static var rollbackNothingOlder: String {
        text("updater.rollback.nothingOlder", "This Mac keeps no build older than the one running.")
    }
    static func rollbackRelaunchFailed(_ version: String) -> String {
        format("updater.rollback.relaunchFailed", "cmux %@ is in place, but cmux could not reopen itself. Quit cmux and open it again to finish.", version)
    }
    // Go back (the Updated card, the menu, the progress on the notice card)
    static func versionFrom(_ version: String, _ day: String) -> String {
        format("updater.goBack.versionFrom", "%1$@ from %2$@", version, day)
    }
    static func goBackTitle(_ label: String) -> String { format("updater.goBack.title", "Go Back to %@", label) }
    static var revertChecking: String { text("updater.goBack.checking", "Checking the kept build…") }
    static var revertFinding: String { text("updater.goBack.finding", "Finding the previous build…") }
    static var revertDownloading: String { text("updater.goBack.downloading", "Downloading…") }
    static var revertVerifying: String { text("updater.goBack.verifying", "Checking the signature…") }
    static var revertSwapping: String { text("updater.goBack.swapping", "Putting it in place…") }
    static var revertRestarting: String { text("updater.goBack.restarting", "Restarting…") }
    static var revertFailed: String { text("updater.goBack.failed", "Could Not Go Back") }
    static func revertGoingBack(_ label: String) -> String { format("updater.goBack.going", "Going Back to %@", label) }
    static var revertGoingBackPlain: String { text("updater.goBack.goingPlain", "Going Back to the Previous Build") }

    // Test feed
    static var testFeedRefused: String {
        text("updater.testFeed.refused", "A test update feed needs a DEV or NIGHTLY build and an https address (http only on this Mac).")
    }
    static var testFeedTitle: String { text("updater.testFeed.title", "Test Update Feed") }
    static var testFeedUseReal: String { text("updater.testFeed.useReal", "Use Real Feed") }


    /// The footer pill's tooltip and VoiceOver label (SIDEBAR-FOOTER-MINIMAL):
    /// the relaunch keeps terminals and agents (browser pages reload).
    static var restartKeepsSessions: String {
        text("updater.pill.restartKeepsSessions", "Restart to update. Your terminals and agents keep running.")
    }

    static var restartToUpdate: String { text("updater.card.restartToUpdate", "Restart to Update") }
    static var automaticUpdates: String { text("updater.card.automaticUpdates", "Automatic Updates") }
    static var seeAllChanges: String { text("updater.card.seeAllChanges", "See all changes") }
    static func downloadedHeadline(_ version: String) -> String {
        format("updater.card.downloaded", "Update %@ downloaded. Click to restart and install.", version)
    }
    static var downloadedHeadlineNoVersion: String {
        text("updater.card.downloadedNoVersion", "Update downloaded. Click to restart and install.")
    }
    /// An automatic install held past its bound (``UpdateRelaunchHoldState/surfaced``): why it waits.
    static func heldHeadline(_ reason: UpdateRelaunchMoment.Interruption) -> String {
        switch reason {
        case .modal: text("updater.held.modal", "The update waits to restart while a dialog is open. Restart to Update installs it now.")
        case .sheet: text("updater.held.sheet", "The update waits to restart while a sheet is open. Restart to Update installs it now.")
        case .menu: text("updater.held.menu", "The update waits to restart while a menu is open. Restart to Update installs it now.")
        case .composing: text("updater.held.composing", "The update waits to restart while you compose text. Restart to Update installs it now.")
        case .notIdle: text("updater.held.notIdle", "The update waits until cmux is idle. Restart to Update installs now.")
        case .unsentDraft: text("updater.held.unsentDraft", "The update waits to restart while a message is unsent. Restart to Update installs it now.")
        case .unknown: text("updater.held.unknown", "The update waits until cmux can tell no agent is working. Restart to Update installs it now.")
        case .backoff: text("updater.held.backoff", "The update will try to restart again in a little while. Restart to Update installs it now.")
        }
    }
    // Settings > Updates' App Update card: when this build arrived and when the next check runs.
    static var settingsLastUpdated: String { text("updater.settings.lastUpdated", "Last Updated") }
    static var settingsNextCheck: String { text("updater.settings.nextCheck", "Next Check") }
    static var settingsNextCheckSoon: String { text("updater.settings.nextCheckSoon", "Soon") }
    static var settingsNextCheckOff: String { text("updater.settings.nextCheckOff", "Automatic checks are off") }
    static var keepsRunning: String { text("updater.card.keepsRunning", "Your terminals and agents keep running.") }
    static var whatsChanged: String { text("updater.card.whatsChanged", "What's changed") }
    static func moreChanges(_ count: Int) -> String {
        count == 1 ? text("updater.card.oneMoreChange", "1 more change") : format("updater.card.moreChanges", "%ld more changes", count)
    }

    // The tips card (BOTTOM-LEFT-CARDS K1)
    static var tipEyebrow: String { text("updater.tip.eyebrow", "Did you know?") }
    static var tipDismiss: String { text("updater.tip.dismiss", "Hide This Tip") }
    // The one-time GitHub star ask (``StarPromptCenter``)
    static var starTitle: String { text("updater.star.title", "Star cmux on GitHub") }
    static var starDetail: String { text("updater.star.detail", "A star helps other developers find it.") }
    static var starOpen: String { text("updater.star.open", "Open GitHub") }

    // Details
    static func currentVersion(_ version: String, _ build: String) -> String {
        format("updater.detail.currentVersion", "You have cmux %@ (%@).", version, build)
    }
    static func onChannel(_ version: String, _ build: String, _ channel: String) -> String {
        format("updater.detail.onChannel", "cmux %@ (%@) is the newest %@ build.", version, build, channel)
    }
    static func devProbeFound(_ version: String) -> String {
        format("updater.detail.devProbeFound", "%@ is available. Development builds don't install updates.", version)
    }
    static func requiresMacOS(_ version: String, _ required: String, _ system: String) -> String {
        format("updater.detail.requiresMacOS", "cmux %@ requires macOS %@ or later. This Mac runs macOS %@, so it stays on the current version.", version, required, system)
    }
    // Update Status (`updates.status`): the palette's toast and the CLI answer's `line`.
    static func statusNothingStaged(_ running: String) -> String {
        format("updater.status.nothingStaged", "cmux %@ is running. No update is staged.", running)
    }
    static func statusReady(_ running: String, _ staged: String) -> String {
        format("updater.status.ready", "cmux %1$@ is running. %2$@ is staged and installs on relaunch.", running, staged)
    }
    static func statusHeld(_ running: String, _ staged: String, _ reason: String) -> String {
        format("updater.status.held", "cmux %1$@ is running. %2$@ is staged; the relaunch waits: %3$@.", running, staged, reason)
    }
    static func statusInstalling(_ running: String) -> String {
        format("updater.status.installing", "cmux %@ is running. The update is installing.", running)
    }
    static var readyDetail: String { text("updater.detail.ready", "Relaunch to finish. Terminals keep running.") }
    // The update notice card (Lawrence 2026-10-09)
    static func youHave(_ version: String) -> String { format("updater.notice.youHave", "You have %@.", version) }
    static func upToDateDetail(_ version: String) -> String {
        format("updater.notice.upToDateDetail", "Version %@, checked just now", version)
    }
    static func newerThanLatestDetail(_ current: String, _ latest: String) -> String {
        format("updater.notice.newerThanLatestDetail", "You have %1$@; the latest on this feed is %2$@.", current, latest)
    }
    static func newerThanLatestNoVersion(_ current: String) -> String {
        format("updater.notice.newerThanLatestNoVersion", "You have %@, which is newer than the latest release on this feed.", current)
    }
    static func channelLockedReason(_ channel: String) -> String {
        format("updater.settings.channelLocked", "This build follows the fixed %@ feed. Changing channels requires installing that app build.", channel)
    }
    // The loading card through a download and install (Lawrence 2026-10-20).
    static func downloadedOf(_ received: String, _ expected: String, _ percent: String) -> String {
        format("updater.notice.downloadedOf", "%1$@ of %2$@ · %3$@", received, expected, percent)
    }
    /// The line under a download's bytes: its time left, rounded (``UpdateTransferRate``).
    static func secondsLeft(_ seconds: Int) -> String { format("updater.notice.secondsLeft", "About %lld s left", seconds) }
    static func minutesLeft(_ minutes: Int) -> String { format("updater.notice.minutesLeft", "About %lld min left", minutes) }
    static var preparingDetail: String { text("updater.notice.preparingDetail", "Verifying and unpacking the update.") }
    static var installingUpdate: String { text("updater.notice.installingTitle", "Installing Update") }
    static var relaunchingDetail: String {
        text("updater.notice.relaunchingDetail", "cmux relaunches in a moment.")
    }
    static func checkingNewVersion(seconds: Int) -> String {
        format("updater.notice.checkingNewVersion",
               "The installer checks the new version (%lld s).",
               seconds)
    }
    static var installStalled: String { text("updater.notice.stalledTitle", "Update Did Not Relaunch") }
    static func installStalledDetail(minutes: Int) -> String {
        format("updater.notice.stalledDetail", "cmux waited %lld min for the installer. Your windows are back. Details shows the update log.", minutes)
    }
    // retry-prompt-ok: an update check that leads to a download and install; the scheduled check also runs again by itself
    static var checkFailedDetail: String { text("updater.notice.checkFailedDetail", "Check your connection and try again.") }
    static var noticeDismiss: String { text("updater.notice.dismiss", "Dismiss") }
    // Short notice titles; the version goes in the detail line.
    static var noticeAvailable: String { text("updater.notice.available", "Update Available") }
    // The newest build replaces a stale or pulled one (UpdateCard.gettingNewest)
    static var gettingNewest: String { text("updater.notice.gettingNewest", "Getting the Newest Build…") }
    static var runningBuildPulled: String { text("updater.notice.runningBuildPulled", "This build was pulled.") }
    static var noticeCheckFailed: String { text("updater.notice.checkFailed", "Update Check Failed") }
    static func foundVersion(_ version: String) -> String { format("updater.notice.foundVersion", "Version %@", version) }
    // The update changelog (cx-lntk)
    static func versionDate(_ version: String, _ date: String) -> String {
        format("updater.changelog.versionDate", "%1$@ · %2$@", version, date)
    }
    static var changelogNew: String { text("updater.changelog.new", "New") }
    static var changelogFixed: String { text("updater.changelog.fixed", "Fixed") }
    static var changelogChanged: String { text("updater.changelog.changed", "Changed") }
    static func needsMacOSDetail(_ version: String, _ required: String) -> String {
        format("updater.notice.needsMacOS", "Needs macOS %1$@ for %2$@", required, version)
    }

    // Buttons
    static var install: String { text("updater.button.install", "Install and Relaunch") }
    static var later: String { text("updater.button.later", "Later") }
    static var cancel: String { text("updater.button.cancel", "Cancel") }
    // retry-prompt-ok: an update check, download or install: downloads and replaces binaries
    static var retry: String { text("updater.button.retry", "Try Again") }
    static var done: String { text("updater.button.done", "Done") }
    static var relaunch: String { text("updater.button.relaunch", "Relaunch") }
    static var releaseNotes: String { text("updater.button.releaseNotes", "Release Notes") }
    static var update: String { text("updater.button.update", "Update") }
    static var details: String { text("updater.button.details", "Details") }

    // Channels
    static func channel(_ track: UpdateTrack) -> String {
        switch track {
        case .stable: text("updater.channel.stable", "stable")
        // cmux NEXT's own app name says NEXT; its ring reads as nightly.
        case .nightly, .nightlyNext: text("updater.channel.nightly", "nightly")
        case .rc: text("updater.channel.rc", "release candidate")
        case .development: text("updater.channel.development", "development")
        }
    }

    // Unavailable reasons
    static var disabledDevelopment: String { text("updater.disabled.development", "Development builds do not install updates.") }
    static var disabledMissingKey: String { text("updater.disabled.missingKey", "This build has no update signing key, so it cannot verify updates.") }
    static var disabledManaged: String { text("updater.disabled.managed", "Your organization manages cmux updates on this Mac.") }
    static var installNeedsPasswordForCommand: String {
        text("updater.disabled.needsPasswordForCommand", "Installing this update needs an administrator's password. Click Update in cmux to install it.")
    }
    static var disabledUnknown: String { text("updater.disabled.unknown", "The updater is not available in this build.") }
    static func cannotSwitch(to target: String, from track: String) -> String {
        format("updater.disabled.cannotSwitch", "A %@ build cannot switch to %@.", track, target)
    }

    /// "What's in this build": the PRs a staged update brings (Settings > Updates).
    static var pullRequestsTitle: String { text("updater.prs.title", "What's in this build") }
    /// Its heading for PRs whose notes name no area.
    static var pullRequestsOther: String { text("updater.prs.other", "Other") }
}
