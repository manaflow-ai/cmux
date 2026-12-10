import CmuxNextWakeups
import Foundation

/// The staged build's pre-warm (``StagedUpdatePrewarm``): started once per build, when the update is
/// staged. An install click does not wait for it (#66176): the install stops it (``UpdaterService/stopPrewarmForInstall()``).
struct StagedPrewarmRun {
    let build: String
    let started: ContinuousClock.Instant
    let urgency: StagedUpdatePrewarm.Urgency
    /// The pre-warm's log line once it ended; nil while it runs.
    var line: String?
    /// The pre-warm's task: cancelling it starts no further run (``UpdaterService/stopPrewarm(_:)``).
    var task: Task<Void, Never>?
    /// The process groups its runs started: the stop kills them and waits for every member to exit.
    var groups = PrewarmProcessGroups()
}

extension UpdaterService {
    /// The staged build whose first launch was pre-warmed or is being pre-warmed.
    var prewarmedBuild: String? { prewarmRun?.build }

    /// Pre-warms the staged build's first launch once per build (``StagedUpdatePrewarm``), as soon as
    /// it is staged (`trigger` says what started it, for the log). Only a build newer than the running
    /// one: it knows ``StagedUpdatePrewarm/argument`` because the running build does, so an older
    /// staged build (a switch back) never gets an argument it would not stop on. Returns why nothing
    /// was started, or nil when a pre-warm of the staged build runs or ran.
    ///
    /// Every outcome goes to the update log at once: `launch pre-warm of <build>: started (<trigger>)`, then a
    /// line after the scan and after each run, or `launch pre-warm: skipped (<why>)` once per build
    /// and reason. A pre-warm that never ran can no longer be silent (Leo's NIGHTLY had no line at all).
    @discardableResult
    func prewarmStagedUpdate(trigger: String = "staged") -> String? {
        guard let build = stagedBuild(), !build.isEmpty else { return skipPrewarm(of: nil, "no staged build") }
        if prewarmRun?.build == build { return nil }
        guard let bundleIdentifier = identity.bundleIdentifier else { return skipPrewarm(of: build, "no bundle id") }
        guard AppcastSelector.isOlder(identity.build, than: build) else {
            return skipPrewarm(of: build, "staged build \(build) is not newer than running build \(identity.build)")
        }
        // Another build's pre-warm still running (Sparkle staged a newer build itself): its folder is gone or going.
        stopPrewarm(": build \(build) is staged instead")
        let urgency = StagedUpdatePrewarm.Urgency()
        prewarmRun = StagedPrewarmRun(build: build, started: ContinuousClock.now, urgency: urgency)
        log.append("launch pre-warm of \(build): started (\(trigger))")
        let prewarm = StagedUpdatePrewarm(installations: UpdateInstallPreflight.stagedInstallations(bundleIdentifier: bundleIdentifier),
                                          bundleIdentifier: bundleIdentifier, build: build)
        let runner = prewarmRunner, log = log, work = work
        // Each run's group leader, so a stop kills and waits for its group (``stopPrewarm(_:)``).
        let launched: (@Sendable (Int32) -> Void)?
        if let groups = prewarmRun?.groups { launched = { pid in groups.launched(pid) } } else { launched = nil }
        let marker = prewarmMarker(bundleIdentifier: bundleIdentifier)
        // task-owner: one pre-warm per staged build; ends after its last process (each stopped at its timeout).
        // Best effort until an install click (``UpdaterService/send(_:)`` raises `urgency`); its folder
        // scan runs on a files lane slot of its own
        // (``StagedUpdatePrewarm/perform(work:processes:timeout:total:clock:marker:urgency:launched:progress:)``), its processes through AsyncProcess.
        prewarmRun?.task = Task.detached(priority: WorkPriority.bestEffort.taskPriority) { [weak self] in
            let line: String
            if let runner { line = await runner(prewarm) } else { line = await prewarm.perform(work: work, marker: marker, urgency: urgency, launched: launched, progress: { log.append($0) }) }
            log.append(line)
            await self?.prewarmEnded(urgency, line: line)
        }
        return nil
    }

    /// Stops the staged build's pre-warm if it still runs, before the installer moves the staged copy (cmux#63767).
    /// Every install reaches this: ``updaterWillInstallUpdate(build:)`` and ``updaterWillRelaunchApplication()``.
    func stopPrewarmForInstall() {
        stopPrewarm(" for the install")
    }

    /// Cancels the staged update's installer (``cancelStaged``), stopping its pre-warm first (cmux#63767): Sparkle's
    /// cancel removes the staging folder, and Leo's NIGHTLY crashed exactly so, a newer build replacing the staged one
    /// 1 s after its pre-warm started. Every cancel of a staged update in this app goes through here.
    /// - Returns: whether an installer was held and is now cancelled.
    func cancelStagedUpdate() -> Bool {
        stopPrewarm(": the staged update was cancelled")
        return cancelStaged()
    }

    /// Stops the staged build's pre-warm if it still runs, before its files move or go; `why` ends its log line
    /// (`launch pre-warm of <build>: stopped<why>`, so `" for the install"` or `": the staged update was cancelled"`).
    ///
    /// Sparkle swaps the staged bundle into place on an install and removes its staging folder on an install or a
    /// cancel; a pre-warm process still starting from there loads half a bundle and dies in dyld ("Library not
    /// loaded: @rpath/Sparkle.framework", SIGABRT), a crash report for a process nobody started. Cancelling the
    /// pre-warm's task starts no further run, and every process of its groups gets SIGKILL, and each group's leader has exited, before
    /// this returns (``PrewarmProcessGroups``, at most ``prewarmStopBound``): a run's own stop gives a process 2 s on SIGTERM,
    /// and one that shuts down slowly (Chromium's browser process) kept loading from the folder Sparkle removed
    /// (StagedUpdatePrewarmRealStopTests). A pre-warm that already ended is left as it was.
    func stopPrewarm(_ why: String) {
        guard let run = prewarmRun, run.line == nil, let task = run.task, !task.isCancelled else { return }
        task.cancel()
        let ended = run.groups.killAndWait(bound: Self.prewarmStopBound)
        let processes = ended.map { ended in
            " (\(ended.groups) process groups killed, leaders ended in \(StagedUpdatePrewarm.milliseconds(ended.waited)) ms"
                + (ended.stillRunning > 0 ? ", \(ended.stillRunning) not yet reaped" : "") + ")"
        } ?? ""
        log.append("launch pre-warm of \(run.build): stopped\(why)\(processes)")
    }

    /// How long a stop waits for the pre-warm's SIGKILLed processes to exit before Sparkle goes on.
    static let prewarmStopBound: Duration = .milliseconds(500)

    /// The pre-warm `run` (its ``StagedPrewarmRun/urgency``) ended with `line`. A pre-warm replaced since (another
    /// staged build) changes nothing.
    func prewarmEnded(_ run: StagedUpdatePrewarm.Urgency, line: String) {
        guard prewarmRun?.urgency === run else { return }
        prewarmRun?.line = line
    }

    /// Logs why the staged build's pre-warm did not start, once per build and reason, and leaves it in the build's
    /// marker, so its first launch records why it was not pre-warmed (`skipped:<why>` in `cmux app launch-times`).
    private func skipPrewarm(of build: String?, _ reason: String) -> String {
        let key = "\(build ?? "")|\(reason)"
        guard prewarmSkipLogged != key else { return reason }
        prewarmSkipLogged = key
        log.append("launch pre-warm: skipped (\(reason))")
        // Never the running build: its next launch is a relaunch, which reads `no_record`.
        guard let build, !build.isEmpty, build != identity.build, let bundleIdentifier = identity.bundleIdentifier,
              let marker = prewarmMarker(bundleIdentifier: bundleIdentifier) else { return reason }
        work.post(.userVisible, mayBlock: .files) { StagedUpdatePrewarm.writeLaunchMarker(build: build, step: .skipped(reason), at: marker) }
        return reason
    }

    /// The app's pre-warm marker; nil in a test process, so no test writes the person's marker. The build's first
    /// launch records what it says (`cmux app launch-times`' `prewarmed` and `prewarm_reason`).
    private func prewarmMarker(bundleIdentifier: String) -> URL? {
        let process = ProcessInfo.processInfo
        return UpdateLogFile.isTestProcess(name: process.processName, environment: process.environment)
            ? nil : StagedUpdatePrewarm.launchMarkerURL(bundleIdentifier: bundleIdentifier)
    }
}
