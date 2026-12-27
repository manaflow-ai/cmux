import CmuxNextWakeups
import Foundation

/// The tip app's fast check (Leo 2026-10-24: "I can have a separate thing going on, a separate
/// app where, like, that is able to just track the latest tip"). The tip feed gets a build every 5
/// to 15 minutes, but Sparkle checks once per `updates.checkIntervalSeconds` (an hour by default),
/// and release Sparkle raises any shorter scheduled interval to an hour; nothing checks on
/// activation. So the tip app lagged a merge by an hour or more.
///
/// In the tip app (``UpdateBuildIdentity/isTipBuild``) with `updates.checkAutomatically` on, this
/// reads the feed every ``interval`` while nothing is found, downloading, staged or installing
/// (the read-only probe, as ``StagedUpdateRefresh`` does). When the feed has a build newer than
/// the running one, it starts a check through this app's driver
/// (``UpdateController/checkForUpdates()``, never Sparkle's silent driver), which downloads the
/// build and stages it for the idle install and the Update Ready card; the flow takes a check
/// nobody asked for as a scheduled one, so nothing shows until the build is staged. Once staged,
/// ``StagedUpdateRefresh`` probes at the same interval and swaps in a newer tip. Each build is
/// asked for once: a download that fails waits for a newer build or Sparkle's own schedule, so a
/// broken build never downloads every interval.
///
/// With or without the automatic-install opt-in (`updates.downloadAutomatically`): without it, or
/// while downloads wait for a metered link, the check ends on the update-found step (the
/// sidebar footer's Update Available, which asks before anything downloads). Reads go on while that step
/// waits, shown or hidden: a newer build ends the waiting prompt (Sparkle's dismiss, which skips
/// nothing) and is checked for, so the step always offers the newest build. Never before the
/// settings load, never off the organization's channel, never with the updater disabled, never
/// while the update sheet is open (its details stay as they are), and the person's interval
/// setting is not changed.
///
/// Stop condition and cleanup: the one-shot ``timer`` is armed only while every condition above
/// holds, and is cancelled when the phase moves on (checking, downloading, staged, installing), when automatic checks go off, when the managed channel moves, and at a
/// deadline that finds the updater disabled or the sheet open (``UpdaterService/applyDownloadPolicy()``,
/// run on every download and managed policy change, and ``UpdaterService/updateSheetClosed()`` arm
/// it again). One probe runs at a time and the next waits a whole interval. The timer cancels its
/// sleep when this object goes; a probe in flight ends with its 15-second fetch deadline.
///
/// A cmux NEXT NIGHTLY (track ``UpdateTrack/nightlyNext``, not the tip app; classic ``UpdateTrack/nightly`` too) runs the same check every
/// ``nightlyInterval`` (Leo 2026-10-26: "am I on the latest nightly here, or not? ... why is the
/// last nightly, like, four hours away?"). nightly-next ships every 20 to 40 minutes, and
/// the hourly Sparkle schedule left a NIGHTLY an hour or more behind. A newer build is asked for at
/// once, whether or not its deltas are listed yet: neither the offer nor its automatic download is
/// held back for them (Leo 2026-11-27: "background + incremental should be on by default"). The
/// nightly publish lists deltas 40 to 70 minutes after the full archive, so a wait for them at a
/// release push only left the update on a Download button; a later read takes the delta once listed.
@MainActor
final class TipUpdateCheck {
    /// How often the tip app reads its feed while nothing waits (an internal constant, not a setting).
    static let interval: TimeInterval = 300
    /// How often a NIGHTLY reads its feed while nothing waits (an internal constant, not a setting).
    static let nightlyInterval: TimeInterval = 900
    /// The read interval for `identity`'s app: the tip app's, a NIGHTLY's, or nil (no fast check).
    static func interval(for identity: UpdateBuildIdentity) -> TimeInterval? {
        if identity.isTipBuild { return interval }
        switch identity.track {
        case .nightly, .nightlyNext: return nightlyInterval
        case .stable, .rc, .development: return nil
        }
    }
    /// How long a Download click on a delta-less update waits for a fresh feed check before downloading.
    static let downloadClickProbeDeadline: Duration = .seconds(3)
    /// Starts the check that downloads the newer build; nil runs the driver's ``UpdateController/checkForUpdates()``.
    var startCheck: (() -> Void)?
    /// Whether the update waiting on the update-found step is a Sparkle delta (`true`), a full archive
    /// (`false`), or unknown/not waiting (`nil`).
    var availableIsDelta: (() -> Bool?)?
    /// `updates.checkAutomatically` (``reschedule(automatic:updater:)``).
    private(set) var automatic = true
    /// The probe in flight, if any.
    private(set) var task: Task<Void, Never>?
    /// The newest build this check asked the driver for.
    private(set) var asked: String?
    /// The waiting build already refreshed once after deltas appeared on the feed (prevents re-check loops
    /// when this running build is not one of the feed's delta bases).
    private var refreshedDeltasFor: String?
    /// A Download click waiting on a bounded feed probe before accepting a full-archive update.
    private struct PendingDownload {
        let waiting: String
        let download: @MainActor () -> Void
    }
    private var pendingDownload: PendingDownload?
    private var downloadAfterRefresh = false
    let timer: DemandTimer
    let downloadTimer: DemandTimer
    /// A DEV update-harness copy takes a NIGHTLY's fast check (``UpdaterService/debugReleasePush(_:)``),
    /// so a simulated release push runs the path a NIGHTLY's does.
    var simulatesNightly = false

    init(clock: any Clock<Duration>) {
        timer = DemandTimer(owner: "UpdaterService.tipCheck", clock: clock)
        downloadTimer = DemandTimer(owner: "UpdaterService.downloadClick", clock: clock)
    }

    /// A changed `updates.checkAutomatically`: off ends the pending deadline, on arms one an interval from now.
    func reschedule(automatic: Bool, updater: UpdaterService) {
        if self.automatic != automatic {
            self.automatic = automatic
            timer.cancel()
        }
        refresh(updater)
    }

    /// Arms the next read an interval from now while the tip app may check, else ends the pending one.
    /// Called when the phase, the schedule, the download or managed policy moves, and when the sheet closes.
    func refresh(_ updater: UpdaterService) {
        guard mayCheck(updater) else { return timer.cancel() }
        guard task == nil, !timer.isScheduled, let interval = readInterval(updater) else { return }
        timer.schedule(after: .seconds(interval)) { @MainActor [weak self, weak updater] in
            guard let self, let updater else { return }
            self.run(updater)
        }
    }

    /// The release push (``UpdaterService/releasePushed(_:)``): read the feed now instead of at the
    /// interval's deadline. Joins a read in flight; nothing reads where the interval's read would not.
    /// Returns whether a read runs.
    @discardableResult
    func readNow(_ updater: UpdaterService) -> Bool {
        guard task == nil else { return true }
        guard mayCheck(updater) else { return false }
        timer.cancel()
        run(updater)
        return task != nil
    }

    private func readInterval(_ updater: UpdaterService) -> TimeInterval? {
        Self.interval(for: updater.identity) ?? (simulatesNightly ? Self.nightlyInterval : nil)
    }

    private func mayCheck(_ updater: UpdaterService) -> Bool {
        guard readInterval(updater) != nil, automatic, updater.isStarted, updater.settingsApplied, updater.disabledReason == nil,
              !updater.flow.installRequested, !updater.isSheetPresented(), !updater.isOffManagedChannel,
              !downloadAfterRefresh, pendingDownload == nil else { return false }
        switch updater.flow.phase {
        case .hidden, .note: return true
        // A found update waiting on its ask reads on, unless it is the person's own check's card
        // on screen right now (hidden by its Hide, it reads on like any other). A background check's
        // Notify Only card reads on too, so a newer build replaces it (cmux#66319).
        case .available:
            if updater.flow.userAsked, case .available? = updater.card { return false }
            return true
        case .checking, .downloading, .ready, .installing: return false
        }
    }

    private func run(_ updater: UpdaterService) {
        guard task == nil, mayCheck(updater) else { return }
        let probe = updater.probe()
        task = Task { [weak self, weak updater] in
            let failure = await probe.value
            guard let self, let updater else { return }
            self.task = nil
            self.finish(failure: failure, updater: updater)
            self.refresh(updater)
        }
    }

    /// Download clicked on a waiting update: when Sparkle holds a delta-less full archive
    /// (`availableIsDelta?() == false`), re-read the feed (bounded to ``downloadClickProbeDeadline``)
    /// so post-publish deltas or a newer build replace the stale prompt on this single click.
    func beforeDownload(updater: UpdaterService, download: @escaping @MainActor () -> Void) {
        guard availableIsDelta?() == false, updater.disabledReason == nil,
              let waiting = updater.availableBuild(), !waiting.isEmpty else {
            return download()
        }
        guard pendingDownload == nil, !downloadAfterRefresh else { return }
        pendingDownload = PendingDownload(waiting: waiting, download: download)
        downloadTimer.schedule(after: Self.downloadClickProbeDeadline) { @MainActor [weak self, weak updater] in
            guard let self, let updater, let pending = self.pendingDownload else { return }
            self.pendingDownload = nil
            guard case .available = updater.flow.phase else { return }
            updater.log.append("download click: feed probe timed out; downloading \(pending.waiting)")
            pending.download()
        }
        let probe = updater.probe()
        Task { @MainActor [weak self, weak updater] in
            let failure = await probe.value
            guard let self, let updater, let pending = self.pendingDownload else { return }
            self.pendingDownload = nil
            self.downloadTimer.cancel()
            guard case .available = updater.flow.phase else { return }
            if failure == nil, case .updateAvailable(let item)? = updater.lastProbe?.outcome,
               !updater.isKnownPulled(item.version) {
                let isNewer = AppcastSelector.isOlder(pending.waiting, than: item.version)
                let gainedDeltas = item.version == pending.waiting && item.listsDeltas
                if isNewer || gainedDeltas {
                    self.downloadAfterRefresh = true
                    self.asked = item.version
                    if !isNewer { self.refreshedDeltasFor = item.version }
                    updater.log.append("download click: refreshing \(pending.waiting) for "
                        + (isNewer ? "newer build \(item.version)" : "deltas"))
                    updater.dismissAvailable()
                    updater.send(.checkRequested)
                    if let startCheck = self.startCheck { startCheck() } else { updater.controller?.checkForUpdates() }
                    return
                }
            }
            pending.download()
        }
    }

    /// Follows Sparkle's phase after a Download click refreshed a delta-less prompt, carrying the
    /// click over to the refreshed item without requiring a second click.
    func followDownloadRefresh(_ phase: UpdateIndicatorPhase, previous: UpdateIndicatorPhase, updater: UpdaterService) {
        if case .available = phase {} else if pendingDownload != nil {
            pendingDownload = nil
            downloadTimer.cancel()
        }
        guard downloadAfterRefresh else { return }
        switch phase {
        case .available:
            downloadAfterRefresh = false
            updater.send(.downloadRequested)
        case .downloading:
            downloadAfterRefresh = false
            if updater.preferences.oneClickInstall { updater.send(.installRequested) }
        case .note:
            downloadAfterRefresh = false
            updater.log.append("download click: the refreshed check failed")
            updater.presentUpdateUI?()
        case .ready, .installing:
            downloadAfterRefresh = false
        case .hidden where previous == .checking:
            downloadAfterRefresh = false
        case .checking, .hidden:
            break
        }
    }

    /// The feed answered: a build newer than the running one (and than a rollback's skip) is checked for once,
    /// and a waiting full-archive prompt refreshes once when deltas appear for that same build.
    private func finish(failure: String?, updater: UpdaterService) {
        guard failure == nil, mayCheck(updater), case .updateAvailable(let item)? = updater.lastProbe?.outcome else { return }
        if let skip = updater.defaults.string(forKey: UpdaterService.skipsBuildsThroughKey),
           !AppcastSelector.isOlder(skip, than: item.version) { return }
        if case .available = updater.flow.phase {
            guard let waiting = updater.availableBuild() else { return }
            let isNewer = AppcastSelector.isOlder(waiting, than: item.version)
            let gainedDeltas = waiting == item.version && item.listsDeltas
                && availableIsDelta?() == false && refreshedDeltasFor != item.version
            guard isNewer || gainedDeltas else { return }
            if !isNewer {
                refreshedDeltasFor = item.version
                updater.log.append("fast check: deltas appeared for waiting build \(waiting): refreshing it")
            } else {
                updater.log.append("fast check: build \(item.version) is newer than found build \(waiting): offering it instead")
            }
            updater.dismissAvailable()
        } else if let asked, !AppcastSelector.isOlder(asked, than: item.version) {
            return
        }
        asked = item.version
        updater.log.append("fast check: build \(item.version) is newer than build \(updater.identity.build): checking")
        if let startCheck { startCheck() } else { updater.controller?.checkForUpdates() }
    }
}
