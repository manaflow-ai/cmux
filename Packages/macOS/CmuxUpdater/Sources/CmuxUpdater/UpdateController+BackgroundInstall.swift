public import Foundation
@preconcurrency public import Sparkle

/// Opt-in background installs for hosts that never prompt (cmux-next): found updates download
/// silently, and the ready update waits for ``installStagedUpdate()``. Off by default, which
/// keeps the prompt-driven flow and its defaults unchanged. NEXT disables Sparkle's automatic
/// download driver in its host bundle so this app-owned path is always selected.
extension UpdateController {
    /// Whether found updates download without a prompt and wait staged for the user.
    public var installsUpdatesInBackground: Bool {
        get { driver.installsInBackground }
        set {
            driver.installsInBackground = newValue
            guard newValue else { return }
            if disablesSparkleSilentStagingPreference {
                if disableSparkleSilentStagingIfNeeded() {
                    log.append("background install: disabled Sparkle silent staging; using the replaceable app-owned installer")
                }
            }
        }
    }

    /// Whether a staged background update should install automatically once ready. A host that
    /// preserves daemon sessions across app relaunches bypasses the relaunch gate entirely.
    /// A change with an update already staged applies to it (``UpdateDriver/idlePolicyChanged()``).
    public var installsUpdatesWhenIdle: Bool {
        get { driver.installsWhenIdle }
        set {
            guard driver.installsWhenIdle != newValue else { return }
            driver.installsWhenIdle = newValue
            driver.idlePolicyChanged()
        }
    }

    /// The legacy idle-install wait cap for hosts that opt into ``UpdateRelaunchGate``. cmux-next
    /// leaves the setting available for diagnostics but disables the gate with `holdsUserInstalls`.
    public var idleInstallWaitCap: Duration {
        get { driver.relaunchGate.automaticWaitCap }
        set { driver.relaunchGate.automaticWaitCap = newValue }
    }

    /// Whether this host uses the relaunch gate for user and automatic installs. Set this to false
    /// when the daemon keeps agents and running commands alive across an app relaunch.
    public var holdsUserInstalls: Bool {
        get { driver.holdsUserInstalls }
        set { driver.holdsUserInstalls = newValue }
    }

    /// The downloaded update waiting for ``installStagedUpdate()``, or nil.
    public var stagedUpdate: SUAppcastItem? {
        driver.stagedItem
    }

    /// Requests a scheduled background check. NEXT's `SUAllowsAutomaticUpdates=false` bundle
    /// policy keeps the download in this app-owned driver even when the shared
    /// `SUAutomaticallyUpdate` preference is enabled for classic cmux.
    public func checkInBackground() {
        guard !updater.sessionInProgress else {
            // Sparkle ignores a check while a session runs (the launch probe): run it after.
            log.append("background check queued behind the running session")
            pendingBackgroundCheck = true
            return
        }
        log.append("background check requested")
        updater.checkForUpdatesInBackground()
    }

    /// Installs the staged update and relaunches. The update is staged by this app's driver, which
    /// owns download and install policy for NEXT. If the app is still running
    /// ``InstallWatchdog/defaultTimeout`` after the click, or nothing can install, the click ends
    /// in a visible error that offers a manual download.
    public func installStagedUpdate() {
        if driver.quitInstallCommitted, driver.quitInstall != nil {
            driver.clicksWhileQuitCommitted += 1
            // The first click lets the quit run; a repeat click means it stalled (a refused or hung
            // terminate never reported back): install and relaunch through Sparkle now, never silence.
            guard driver.clicksWhileQuitCommitted > 1 else {
                log.append("background install: click while the app quits for the install; it reopens updated (a repeat click installs now)")
                return
            }
            log.append("background install: repeat click while the committed quit stalls; relaunching through Sparkle now")
            driver.relaunchHeldInstallThroughSparkle()
            armStagedInstallWatchdog()
            return
        }
        if driver.installStaged() || driver.installQuitInstallNow() {
            armStagedInstallWatchdog()
            return
        }
        if case .installing(let installing) = model.state, installing.relaunchBlockers != nil {
            // An automatic install the relaunch gate holds: the click is Install Now.
            log.append("background install: click on a held relaunch; installing now")
            installing.retryTerminatingApplication()
            armStagedInstallWatchdog()
            return
        }
        if case .installing(let installing) = model.state, installing.isAutoUpdate {
            log.append("background install: installing the update Sparkle staged silently")
            driver.quitInstallItem = nil
            model.setState(.installing(.init(retryTerminatingApplication: {}, dismiss: {})))
            driver.relaunchIsAutomatic = false
            installing.retryTerminatingApplication()
            armStagedInstallWatchdog()
            return
        }
        setInstallDidNotStartError(diagnostic: "install clicked with no staged update (state=\(model.state))")
    }

    /// Whether the app still means to quit for an automatic install: false once a click, a cancel
    /// or the session's end took it over (``dropQuitInstall()``).
    public var waitsToQuitForInstall: Bool {
        driver.quitInstall != nil
    }

    /// The host's wait for the moment ended and its helper quits the app now: a click no longer
    /// installs through Sparkle (``UpdateActionDelegate/updaterQuitsForAutomaticInstall(build:)``).
    public func commitQuitInstall() {
        driver.commitQuitInstall()
    }

    /// The automatic install the app meant to quit for was taken over (a click, a cancel, the
    /// session's end) while it waited: its held reply goes, so nothing installs it later.
    public func dropQuitInstall() {
        driver.quitInstall = nil
    }

    /// The automatic install the app quit for did not end it (the quit was refused, or the helper
    /// that reopens the app could not start): the update is staged again and waits for a click
    /// (``UpdateActionDelegate/updaterQuitsForAutomaticInstall(build:)``). No-op otherwise.
    public func restageAfterDeclinedQuit() {
        driver.restageAfterDeclinedQuit()
    }

    /// The automatic install the app was to quit for: the user came into the app meanwhile, so
    /// Sparkle installs and relaunches it as for a click (activating). No-op otherwise.
    public func relaunchHeldInstallThroughSparkle() {
        driver.relaunchHeldInstallThroughSparkle()
    }

    /// The app should quit for the installer within ``InstallWatchdog/defaultTimeout``; a click that
    /// leaves it running becomes the "couldn't start the update" error with its retry.
    private func armStagedInstallWatchdog() {
        installWatchdog.arm { [weak self] in
            guard let self else { return }
            self.setInstallDidNotStartError(diagnostic: "the app was still running \(Int(self.installWatchdog.timeoutSeconds))s after the install click (state=\(self.model.state))")
        }
    }

    /// Installs the update downloading in the background as soon as it is ready: the user
    /// clicked while it was still downloading.
    public func installWhenStaged() {
        guard driver.stagedInstall == nil else { return installStagedUpdate() }
        driver.installsWhenStaged = true
    }

    /// Cancels the staged update's pending installer (Sparkle would install it when the app
    /// quits) without skipping its version. A legacy silent installer is cancelled and checked
    /// again before it reaches this ready reply. No-op without one; returns whether cancelled.
    @discardableResult
    public func cancelStagedUpdate() -> Bool {
        driver.cancelStaged()
    }

    /// Whether this driver holds the staged update's installer, so ``cancelStagedUpdate()`` would
    /// cancel it (not one still resuming from Sparkle's silent cycle or already installing).
    public var canCancelStagedUpdate: Bool {
        driver.stagedCancel != nil
    }

    /// Whether the staged update's automatic install waits for a busy agent or the host's hold
    /// (``UpdateActionDelegate/updaterDefersAutomaticInstall(until:)``). Replacing it then only
    /// downloads the next build again while this one still waits.
    public var isHoldingAutomaticInstall: Bool {
        driver.heldAutomaticRelaunch != nil || driver.relaunchGate.isWaiting
    }

    /// With ``installsUpdatesInBackground``: whether a found update downloads at once (true,
    /// the default) or waits as ``UpdateState/updateAvailable(_:)`` for ``acceptAvailableUpdate(byPerson:)``.
    public var downloadsUpdatesInBackground: Bool {
        get { driver.downloadsInBackground }
        set { driver.downloadsInBackground = newValue }
    }

    /// Replacing this app needs an administrator's password (``UpdateInstallAuthorization``): only a person who
    /// is at the Mac may start a download, since Sparkle asks for it on the main thread.
    public var installNeedsPassword: Bool { driver.installNeedsPassword() }

    /// Downloads the update that waits for the user; it then stages like a background download.
    /// `byPerson`: the person asked for it (a click, a command). Without one (downloads came on, a
    /// pulled build's replacement) an update whose install needs an administrator's password keeps
    /// waiting for a click: Sparkle's password dialog holds the main thread with nobody to answer it
    /// (``UpdateInstallAuthorization``). Returns true only then: the update waits for a click.
    @discardableResult
    public func acceptAvailableUpdate(byPerson: Bool) -> Bool {
        guard case .updateAvailable(let available) = model.state, !available.reply.isConsumed else { return false }
        if driver.refusesBuild?(available.appcastItem.versionString) == true {
            log.append("not downloading \(available.appcastItem.versionString): the host refuses it")
            return false
        }
        if !byPerson, driver.installNeedsPassword() {
            log.append("not downloading \(available.appcastItem.versionString) by itself: installing it needs an administrator's password; it waits for a click")
            return true
        }
        driver.acceptInBackground(available)
        return false
    }

    /// Sparkle's automatic-check schedule (the `SU*` keys; Sparkle persists them and restarts
    /// its cycle). Writes only what changed.
    public func setSchedule(automaticChecks: Bool, interval: TimeInterval) {
        if updater.automaticallyChecksForUpdates != automaticChecks { updater.automaticallyChecksForUpdates = automaticChecks }
        if updater.updateCheckInterval != interval { updater.updateCheckInterval = interval }
    }

    /// A feed URL that replaces the baked `SUFeedURL` for every check (test feeds); nil uses
    /// the baked feed. Sparkle still requires the app's EdDSA key on every item.
    public var feedOverride: String? {
        get { driver.feedOverride }
        set { driver.feedOverride = newValue }
    }

    /// The release ring (`updates.channel`) whose appcast items are offered; the next check
    /// uses it. Only the cmux-next feed has rings.
    public var ring: UpdateRing {
        get { driver.ring }
        set { driver.ring = newValue }
    }

    /// Builds at or below this `sparkle:version` are not offered (the build a rollback left).
    public var skipsBuildsThrough: String? {
        get { driver.skipsBuildsThrough }
        set { driver.skipsBuildsThrough = newValue }
    }

    /// A found build waits for the person's click (``acceptAvailableUpdate(byPerson:)``) even when updates
    /// install in the background: the host sets it while the build the person picked runs.
    public var asksBeforeInstalling: Bool {
        get { driver.asksBeforeInstalling }
        set { driver.asksBeforeInstalling = newValue }
    }

    /// Whether the host refuses a found build by its `sparkle:version` (cmux NEXT: a pulled
    /// build): it is dismissed when found, before any download or prompt, and never accepted.
    public var refusesUpdate: (@MainActor (String) -> Bool)? {
        get { driver.refusesBuild }
        set { driver.refusesBuild = newValue }
    }

    /// Refreshes the host's refusal policy before an appcast item is offered or downloaded.
    /// A bounded async read may finish after the appcast, but the item waits for this read.
    public var prepareUpdate: (@MainActor () async -> Void)? {
        get { driver.prepareUpdate }
        set { driver.prepareUpdate = newValue }
    }
}

/// Appcast item metadata handed to ``UpdateController/verifyUpdateItem`` before download (CMUX-2531).
public nonisolated struct UpdateVerificationTarget: Sendable, Equatable {
    public let version: String
    public let fileURL: URL?
    public let contentLength: Int?
    public let edSignature: String?

    public init(version: String, fileURL: URL?, contentLength: Int?, edSignature: String?) {
        self.version = version
        self.fileURL = fileURL
        self.contentLength = contentLength
        self.edSignature = edSignature
    }
}

extension UpdateController {
    /// Optional async pre-download security verifier for a found appcast item (CMUX-2531).
    /// Returning a non-nil refusal reason dismisses the update before download or prompt.
    public var verifyUpdateItem: (@MainActor (UpdateVerificationTarget) async -> String?)? {
        get { driver.verifyUpdateItem }
        set { driver.verifyUpdateItem = newValue }
    }
}
