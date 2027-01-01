import Foundation

extension UpdaterService {
    /// The newer build installed in this app's bundle on disk while this process still runs the
    /// build it launched with, or nil (``InstalledBuildWatch``). It offers the same Restart to Update
    /// as a staged update (``restartableUpdate``, ``readyCard``), and never relaunches by itself.
    public var installedBuild: InstalledBuild? { installedNewerBuild }

    /// Reads the bundle on disk now. Called at launch, when the app becomes active, and after every
    /// update cycle (Sparkle's scheduled, launch, wake or asked check); nothing polls.
    public func checkInstalledBuild() {
        // A local development build is rebuilt under itself all day: it never nags.
        guard identity.track != .development else { return }
        let found = InstalledBuildWatch.newerInstalledBuild(running: identity.build, installed: readInstalledBuild())
        guard found != installedNewerBuild else { return }
        installedNewerBuild = found
        installedBuildNotesTask?.task.cancel()
        installedBuildNotesTask = nil
        installedBuildNotes = nil
        if let found { loadInstalledBuildNotes(for: found) }
        log.append(found.map { "the installed build \($0.build) is newer than the running build \(identity.build)" }
            ?? "the installed build is the running build again")
    }

    /// Reads the installed build's verified notes once, so its ready card explains what is waiting
    /// on disk before the person relaunches into it.
    private func loadInstalledBuildNotes(for installed: InstalledBuild) {
        let build = installed.build
        let load = notesLoader ?? { [releaseNotes] build in await releaseNotes?.notes(for: build) }
        let task = Task { [weak self] in
            let notes = await load(build)
            guard let self, !Task.isCancelled, self.installedNewerBuild?.build == build else { return }
            self.installedBuildNotes = notes
            self.log.append("installed build notes: \(build) \(notes == nil ? "none" : "\(notes?.changeItems.count ?? 0) changes")")
        }
        installedBuildNotesTask = (build, task)
    }

    /// Restart to Update with no staged update: the installed build is already on disk, so the app
    /// only has to quit and open again. Returns whether it took the click.
    func relaunchIntoInstalledBuild() -> Bool {
        guard let installed = installedNewerBuild, !hasStagedSparkleUpdate, let relaunchInstalledBuild else { return false }
        // A repeat click starts the relaunch again (a quit that was refused or stalled), never nothing.
        log.append(installClickWaiting ? "restart to update: repeat click; relaunching into the installed build again"
                                       : "restart to update: relaunching into the installed build")
        automaticInstallInFlight = false
        installingBuild = installed.build
        installClickWaiting = true
        onNextQuitRefused? { [weak self] in self?.abandonInstall() }
        updaterWillRelaunchApplication()
        relaunchInstalledBuild()
        return true
    }

    /// `cmux app relaunch` (`relaunchKeepSessions`): starts the helper that opens this app's bundle
    /// again once this process has exited (the newer installed build, when one replaced it); the
    /// caller then quits. False when the helper could not start, and the app must stay.
    public func startRelaunchAfterQuit() -> Bool {
        log.append(installedNewerBuild.map { "app relaunch: into the installed build \($0.build)" } ?? "app relaunch: the running build again")
        return InstalledBuildRelaunch.start(bundle: Bundle.main.bundleURL)
    }

    /// Whether Sparkle itself holds a downloaded update (its install, not a relaunch, is the click).
    var hasStagedSparkleUpdate: Bool {
        if case .ready = sourcePhase { return true }
        return false
    }
}
