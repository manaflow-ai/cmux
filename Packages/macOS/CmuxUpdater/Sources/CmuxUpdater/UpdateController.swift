public import Foundation
@preconcurrency import Sparkle
public import CmuxUpdaterCore
import Security

/// Coordinates cmux's custom Sparkle update flow: owns the `SPUUpdater` and its
/// ``UpdateDriver``, exposes the observable ``UpdateStateModel``, and sequences the
/// user-facing actions (check, attempt-and-install).
///
/// The previous implementation observed the model's `@Published` state through Combine
/// (`$state.sink`, `Publishers.CombineLatest`). This version consumes the model's
/// ``UpdateStateModel/stateChanges()`` `AsyncStream` in one long-lived main-actor task and
/// runs its reactions (attempt-update via ``AttemptUpdateCoordinator``, "no updates"
/// auto-dismiss) as plain state-machine logic. Bounded delays (and the updater-readiness wait)
/// use the injected ``UpdateClock``.
///
/// Construct one at app startup, set ``actionDelegate``, and inject it where the update menu
/// items and pill live. This is the package's composition surface; the app target supplies the
/// concrete ``UpdateLogging`` and ``UpdateActionDelegate``.
@MainActor
public final class UpdateController {
    let updater: any UpdaterHandle
    // `driver` and `log` are internal (not private) so `UpdateController+InstallAttempt.swift`
    // can reach them; they stay module-internal.
    let driver: UpdateDriver
    let log: any UpdateLogging
    let clock: any UpdateClock
    private let defaults: UserDefaults
    private let fileManager: FileManager
    private let hostBundle: Bundle
    /// Hosts that still permit Sparkle's silent driver leave this true so the app-owned driver can
    /// replace its staged installer. NEXT release bundles set `SUAllowsAutomaticUpdates=false`,
    /// so Sparkle never starts that silent path and this preference stays untouched.
    public var disablesSparkleSilentStagingPreference = true
    /// Whether the running build is a cmux DEV/staging build that must never be compared against
    /// the public release appcast. See ``UpdateFeedResolver/isDevLikeBundleIdentifier(_:)``.
    let isDevLikeBundle: Bool

    /// Background mode owns the staged installer so a later feed check can replace it. Keep this
    /// preference mutation beside the private defaults store; extensions use this narrow seam.
    @discardableResult
    func disableSparkleSilentStagingIfNeeded() -> Bool {
        guard disablesSparkleSilentStagingPreference else { return false }
        guard defaults.bool(forKey: UpdateSettings.automaticallyUpdateKey) else { return false }
        defaults.set(false, forKey: UpdateSettings.automaticallyUpdateKey)
        return true
    }

    /// When Sparkle last checked the feed (by itself or for the person); nil before the first check.
    public var lastUpdateCheckDate: Date? { updater.lastUpdateCheckDate }
    /// The scheduled check's interval in seconds, nil while automatic checks are off.
    public var scheduledCheckInterval: TimeInterval? {
        updater.automaticallyChecksForUpdates ? updater.updateCheckInterval : nil
    }

    /// Host actions the updater delegates upward (retry, relaunch prep). Forwarded to the driver.
    public weak var actionDelegate: (any UpdateActionDelegate)? {
        didSet { driver.actionDelegate = actionDelegate }
    }

    // Reaction state (replaces the Combine subscriptions).
    /// Sequences "re-resolve to the latest, then install" so the install path never installs the
    /// version that was captured when the prompt was first surfaced (issue #6366). Internal for
    /// `UpdateController+InstallAttempt.swift`.
    var attemptCoordinator = AttemptUpdateCoordinator()
    private var stateReactionTask: Task<Void, Never>?
    private var noUpdateDismissTask: Task<Void, Never>?
    var pendingCheckIntent: UpdateCheckIntent?
    var activeCheckIntent: UpdateCheckIntent?
    /// A ``checkInBackground()`` that waits for the running session to end.
    var pendingBackgroundCheck = false
    /// The wake observer and the pending check after a wake (`UpdateController+Wake.swift`).
    var wakeObservation: Task<Void, Never>?
    var wakeCheckTask: Task<Void, Never>?
    /// Runs after every Sparkle update cycle (scheduled, launch, wake, or asked for).
    public var onUpdateCycleFinished: (@MainActor () -> Void)?
    /// Armed when the user asks to install; fires a visible "Update Didn't Start" error if the
    /// flow never reaches downloading/installing (or another visible outcome). See
    /// ``attemptUpdate`` in `UpdateController+InstallAttempt.swift` (internal for that file).
    let installWatchdog: InstallWatchdog

    // Readiness retry. Sparkle's `canCheckForUpdates` exposes no push signal usable under
    // Swift 6 strict concurrency (KVO on the @MainActor `SPUUpdater` "sends" a non-Sendable
    // value into the change handler, and `addObserver(_:forKeyPath:)` is forbidden), so
    // readiness is awaited with a bounded retry on the injected clock — behavior-identical to
    // the original 0.25s x 20 poll, cancellable, and testable with a fake clock.
    var readyCheckTask: Task<Void, Never>?
    let readyRetryDelay: Duration = .milliseconds(250)
    let readyRetryCount = 20

    private(set) var didStartUpdater = false
    /// `DisableAutoUpdate` (MDM), read on every start and check request.
    let isDisabledByPolicy: () -> Bool

    /// The observable model the UI renders from.
    public var model: UpdateStateModel { driver.model }

    /// Creates a controller, applying the Sparkle preference defaults and wiring the updater.
    ///
    /// - Parameters:
    ///   - log: The update log sink (the app's `UpdateLogStore`).
    ///   - clock: Clock for bounded UI delays. Defaults to ``SystemUpdateClock``.
    ///   - settings: The Sparkle defaults/migration configuration. Defaults to cmux's 15-minute check.
    ///   - hostBundle: The bundle Sparkle reads its configuration and version from.
    ///   - defaults: The `UserDefaults` the settings are applied to.
    ///   - fileManager: Filesystem access for the Sparkle installation-cache workaround;
    ///     injectable so tests can avoid touching the real filesystem.
    ///   - isDevLikeBundle: Overrides whether this is a DEV/staging build. Defaults to `nil`,
    ///     which derives it from `hostBundle.bundleIdentifier` via ``UpdateFeedResolver/isDevLikeBundleIdentifier(_:)``.
    ///     Injectable because a `Bundle` with an arbitrary identifier cannot be constructed in tests.
    /// - Parameter isDisabledByPolicy: The host's `DisableAutoUpdate` managed
    ///   policy. While it returns true the updater is never started and manual
    ///   checks are suppressed; the package stays free of the settings
    ///   dependency, so the app injects the resolver.
    public convenience init(log: any UpdateLogging,
                            clock: any UpdateClock = SystemUpdateClock(),
                            settings: UpdateSettings = UpdateSettings(),
                            hostBundle: Bundle = .main,
                            defaults: UserDefaults = .standard,
                            fileManager: FileManager = .default,
                            isDevLikeBundle: Bool? = nil,
                            isDisabledByPolicy: @escaping () -> Bool = { false }) {
        self.init(log: log,
                  clock: clock,
                  settings: settings,
                  hostBundle: hostBundle,
                  defaults: defaults,
                  fileManager: fileManager,
                  isDevLikeBundle: isDevLikeBundle,
                  isDisabledByPolicy: isDisabledByPolicy,
                  updaterFactory: { driver, hostBundle in
                      SPUUpdater(
                          hostBundle: hostBundle,
                          applicationBundle: hostBundle,
                          userDriver: driver,
                          delegate: driver
                      )
                  })
    }

    /// The designated initializer, with the updater seam exposed.
    ///
    /// - Parameter updaterFactory: Builds the ``UpdaterHandle`` from the freshly created driver
    ///   and host bundle. Production (the convenience init above) always builds a real
    ///   `SPUUpdater`; pipeline tests inject a fake so the reaction loop can be replayed
    ///   deterministically.
    init(log: any UpdateLogging,
         clock: any UpdateClock = SystemUpdateClock(),
         settings: UpdateSettings = UpdateSettings(),
         hostBundle: Bundle = .main,
         defaults: UserDefaults = .standard,
         fileManager: FileManager = .default,
         isDevLikeBundle: Bool? = nil,
         isDisabledByPolicy: @escaping () -> Bool = { false },
         updaterFactory: (UpdateDriver, Bundle) -> any UpdaterHandle) {
        self.log = log
        self.isDisabledByPolicy = isDisabledByPolicy
        self.clock = clock
        self.defaults = defaults
        self.fileManager = fileManager
        self.hostBundle = hostBundle
        let isDevLikeBundle = isDevLikeBundle ?? UpdateFeedResolver.isDevLikeBundleIdentifier(hostBundle.bundleIdentifier)
        self.isDevLikeBundle = isDevLikeBundle
        settings.apply(to: defaults)
        if isDevLikeBundle {
            // DEV (`com.cmuxterm.app.debug[.<tag>]`) and staging (`com.cmuxterm.app.staging[.<tag>]`)
            // builds are produced from local source and are not on the public release train, so
            // they must never query the public appcast. Turning off Sparkle's automatic checks
            // stops the passive vectors: Sparkle never schedules its own background checks, and
            // cmux's immediate launch probe is short-circuited by the
            // `automaticallyChecksForUpdates` guard. Foreground checks are gated separately by
            // `requestUpdateCheck(_:)`.
            defaults.set(false, forKey: UpdateSettings.automaticChecksKey)
        }

        self.installWatchdog = InstallWatchdog(clock: clock)
        let model = UpdateStateModel()
        let driver = UpdateDriver(model: model, log: log, clock: clock, isDevLikeBundle: isDevLikeBundle)
        driver.installNeedsPassword = { [bundle = hostBundle.bundleURL] in UpdateInstallAuthorization.needsPassword(bundle: bundle) }
        self.driver = driver
        self.updater = updaterFactory(driver, hostBundle)
        driver.eventDelegate = self
        startStateReactions()
    }

    deinit {
        stateReactionTask?.cancel()
        noUpdateDismissTask?.cancel()
        readyCheckTask?.cancel()
        wakeObservation?.cancel()
        wakeCheckTask?.cancel()
        // installWatchdog cancels its own pending timer in its deinit (it is released with self).
    }

    // MARK: - Reaction stream

    private func startStateReactions() {
        let changes = model.stateChanges()
        stateReactionTask = Task { @MainActor [weak self] in
            if let self {
                let initialChanges = self.model.drainPendingChanges()
                if initialChanges.isEmpty {
                    self.handleStateChange(self.model.state, overrideState: self.model.overrideState)
                } else {
                    // Construction and the first external mutation may land in the same actor
                    // turn. Replay the mailbox instead of also handling the latest state up front;
                    // doing both processes that state twice and can make an accepted install look
                    // like a later stale prompt (#8368).
                    for change in initialChanges {
                        self.handleStateChange(change.state, overrideState: change.overrideState)
                    }
                }
            }
            for await _ in changes {
                guard let self else { return }
                // Drain every recorded transition in order rather than re-reading the latest
                // state: two transitions landing before this task runs would otherwise conflate,
                // and a control-flow consumer (the attempt coordinator) could miss the
                // `.checking` restart signal or attribute a stale terminal to the new session.
                for change in self.model.drainPendingChanges() {
                    self.handleStateChange(change.state, overrideState: change.overrideState)
                }
            }
        }
    }

    /// Runs the three state reactions for one observed transition. Invoked once on start with
    /// the current model values and then for every drained ``UpdateStateChange``
    /// (the merge of the old `$state.sink`, the attempt sink, and the `CombineLatest` dismiss
    /// observer).
    private func handleStateChange(_ state: UpdateState, overrideState: UpdateState?) {
        // Terminal states the controller sets itself never pass through the driver.
        if UpdateDriver.endsInstallRequest(state) {
            driver.installsWhenStaged = false
            driver.relaunchIsAutomatic = false
        }

        if attemptCoordinator.isMonitoring {
            let action = attemptCoordinator.handleStateChange(state.lifecyclePhase)
            // The watchdog guards one specific install attempt. If that attempt just ended
            // without handing an install to Sparkle (the user cancelled the fresh check, or it
            // terminated in notFound/error), disarm now so the leftover deadline can't fire a
            // spurious "Update Didn't Start" over a later, unrelated check. A `.confirmInstall`
            // hand-off keeps the deadline armed until a resolved state below disarms it.
            if installWatchdog.isArmed,
               installWatchdog.attemptEndedWithoutInstall(
                   action: action,
                   isCoordinatorMonitoring: attemptCoordinator.isMonitoring
               ) {
                installWatchdog.disarm()
            }
            performAttemptAction(action)
        }
        // Disarm the install watchdog the moment the flow progresses the install or shows a clear
        // outcome, so a healthy install (or a real error / "no updates") never trips it.
        if installWatchdog.isArmed, installWatchdog.installAttemptResolved(state.lifecyclePhase) {
            installWatchdog.disarm()
        }
        scheduleNoUpdateDismiss(for: state, overrideState: overrideState)
    }

    // The attempt-update entry point, its coordinator actions, and the install-watchdog trip
    // handling live in `UpdateController+InstallAttempt.swift`.

    // MARK: - "No updates" auto-dismiss

    private func scheduleNoUpdateDismiss(for state: UpdateState, overrideState: UpdateState?) {
        noUpdateDismissTask?.cancel()
        noUpdateDismissTask = nil

        guard overrideState == nil else { return }
        guard case .notFound(let notFound) = state else { return }

        recordUITestTimestamp(key: "noUpdateShownAt")
        noUpdateDismissTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // Bounded, cancellable auto-dismiss delay via the injected clock.
            try? await self.clock.sleep(for: .seconds(UpdateTiming.noUpdateDisplayDuration))
            guard !Task.isCancelled else { return }
            guard self.model.overrideState == nil, case .notFound = self.model.state else { return }
            self.recordUITestTimestamp(key: "noUpdateHiddenAt")
            self.model.setState(.idle)
            notFound.acknowledgement()
        }
    }

    // MARK: - Updater lifecycle

    /// Start the updater. If startup fails, the error is shown via the custom UI.
    @discardableResult
    public func startUpdaterIfNeeded() -> Bool {
        startUpdaterIfNeeded(retryAfterFailure: { [weak self] in
            self?.startUpdaterIfNeeded()
        })
    }

    @discardableResult
    func startUpdaterIfNeeded(retryAfterFailure: @escaping () -> Void) -> Bool {
        guard !didStartUpdater else { return true }
        if isDisabledByPolicy() {
            // Never start Sparkle: no scheduled checks, no launch probe, no
            // downloads. Manual checks are suppressed in `requestUpdateCheck`.
            log.append("updater not started (automatic updates disabled by managed policy)")
            return false
        }
        ensureSparkleInstallationCache()
#if DEBUG
        // Keep the permission-related defaults resettable for UI tests even though the
        // delegate now suppresses Sparkle's permission UI entirely.
        if ProcessInfo.processInfo.environment["CMUX_UI_TEST_RESET_SPARKLE_PERMISSION"] == "1" {
            defaults.removeObject(forKey: UpdateSettings.automaticChecksKey)
            defaults.removeObject(forKey: UpdateSettings.automaticallyUpdateKey)
            defaults.removeObject(forKey: UpdateSettings.scheduledCheckIntervalKey)
            defaults.removeObject(forKey: UpdateSettings.sendProfileInfoKey)
            defaults.removeObject(forKey: UpdateSettings.migrationKey)
            defaults.removeObject(forKey: UpdateSettings.intervalMigrationKey)
            defaults.synchronize()
            log.append("reset sparkle permission defaults (ui test)")
        }
#endif
        if isDevLikeBundle {
            // Re-assert the dev/staging auto-check override immediately before Sparkle starts.
            // The init-time override can be cleared between construction and start — notably the
            // DEBUG reset path above removes this key — and Sparkle reads it at `start()` to decide
            // whether to schedule its own background checks against the public appcast (#6292).
            defaults.set(false, forKey: UpdateSettings.automaticChecksKey)
        }
        do {
            try updater.start()
            didStartUpdater = true
            let interval = Int(updater.updateCheckInterval.rounded())
            log.append(
                "updater started (autoChecks=\(updater.automaticallyChecksForUpdates), interval=\(interval)s, autoDownloads=\(updater.automaticallyDownloadsUpdates))"
            )
            startLaunchUpdateProbeIfNeeded()
            if installsUpdatesInBackground { observeSystemWake() }
            return true
        } catch {
            model.setState(.error(.init(
                error: error,
                retry: { [weak self] in
                    self?.model.setState(.idle)
                    self?.didStartUpdater = false
                    retryAfterFailure()
                },
                dismiss: { [weak self] in
                    self?.model.setState(.idle)
                }
            )))
            return false
        }
    }

    private func startLaunchUpdateProbeIfNeeded() {
        if isDevLikeBundle {
            // DEV/staging builds are not on the public release train; never probe the public
            // appcast (init also disables Sparkle's own scheduled checks). Tear down any probe a
            // prior path may have started. See `UpdateFeedResolver.isDevLikeBundleIdentifier(_:)` (#6292).
            log.append("launch update probe skipped (dev/staging build)")
            return
        }
        guard updater.automaticallyChecksForUpdates else {
            log.append("launch update probe skipped (automatic checks disabled)")
            return
        }

        if installsUpdatesInBackground {
            // Hosts that never prompt check for real at launch: a found update downloads in the
            // background and waits staged, instead of only being noted until the next scheduled
            // check (up to an interval later).
            log.append("starting launch background check")
            checkInBackground()
            return
        }
        // Probe immediately on launch so the sidebar can surface a passive update indicator
        // without waiting for Sparkle's scheduled check or opening interactive update UI.
        log.append("starting launch update probe")
        updater.checkForUpdateInformation()
    }

    private func recordUITestTimestamp(key: String) {
#if DEBUG
        let env = ProcessInfo.processInfo.environment
        guard env["CMUX_UI_TEST_MODE"] == "1" else { return }
        guard let path = env["CMUX_UI_TEST_TIMING_PATH"] else { return }

        let url = URL(fileURLWithPath: path)
        var payload: [String: Double] = [:]
        if let data = try? Data(contentsOf: url),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Double] {
            payload = object
        }
        payload[key] = Date().timeIntervalSince1970
        if let data = try? JSONSerialization.data(withJSONObject: payload) {
            try? data.write(to: url)
        }
#endif
    }

    func ensureSparkleInstallationCache() {
        guard let bundleIdentifier = hostBundle.bundleIdentifier else { return }
        guard let cachesURL = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }

        let baseURL = cachesURL
            .appendingPathComponent(bundleIdentifier)
            .appendingPathComponent("org.sparkle-project.Sparkle")
        let installURL = baseURL.appendingPathComponent("Installation")

        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: installURL.path, isDirectory: &isDirectory) {
            if isDirectory.boolValue {
                removeStaleSparkleStaging(installURL: installURL)
            }
            if !isDirectory.boolValue {
                do {
                    try fileManager.removeItem(at: installURL)
                } catch {
                    log.append("Failed removing Sparkle installation cache file: \(error)")
                    return
                }
            } else {
                return
            }
        }

        do {
            try fileManager.createDirectory(
                at: installURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            log.append("Ensured Sparkle installation cache at \(installURL.path)")
        } catch {
            log.append("Failed creating Sparkle installation cache: \(error)")
        }
    }

    /// Sparkle never revisits `Installation` after an interrupted install, so drop old unsigned copies.
    private func removeStaleSparkleStaging(installURL: URL) {
        let removed = SparkleInstallationStaging(fileManager: fileManager) { appURL in
            guard SparkleInstallationStaging.hasInfoPlist(appURL) else { return false }
            var code: SecStaticCode?
            guard SecStaticCodeCreateWithPath(appURL as CFURL, [], &code) == errSecSuccess, let code else { return false }
            return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckNestedCode), nil) == errSecSuccess
        }.removeStale(installationURL: installURL, currentInstallURL: hostBundle.bundleURL)
        if !removed.isEmpty {
            log.append("Removed \(removed.count) stale Sparkle staging item(s) from \(installURL.path)")
        }
    }
}
