import AppKit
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
        log.append(found.map { "the installed build \($0.build) is newer than the running build \(identity.build)" }
            ?? "the installed build is the running build again")
    }

    /// Restart to Update with no staged update: the installed build is already on disk, so the app
    /// only has to quit and open again. Returns whether it took the click.
    func relaunchIntoInstalledBuild() -> Bool {
        guard installedNewerBuild != nil, !hasStagedSparkleUpdate, relaunchInstalledBuild != nil else { return false }
        // A repeat click starts the relaunch again (a quit that was refused or stalled), never nothing.
        log.append(installClickWaiting ? "restart to update: repeat click; relaunching into the installed build again"
                                       : "restart to update: relaunching into the installed build")
        installClickWaiting = true
        relaunchKeepingSessions()
        return true
    }

    /// The one relaunch of this bundle (Restart to Update for an installed build, Restart cmux UI): the helper starts,
    /// the relaunch hook records Keep Sessions and saves the layout (``updaterWillRelaunchApplication()``), and the app
    /// quits through the normal quit path. A refused quit (an unsaved document's Cancel) ends the helper and brings the
    /// windows back. The quit starts from a run-loop callout: from inside a main-actor Task (a `DemandTimer` fire) a
    /// terminate never quit (the quit's reply needs the main queue that Task holds).
    func relaunchKeepingSessions() {
        guard let start = relaunchInstalledBuild else { return }
        guard let helper = start() else {
            log.append("relaunch: the relaunch helper did not start; cmux keeps running")
            return
        }
        updaterWillRelaunchApplication()
        onNextQuitRefused?({ [weak self] in
            if helper.isRunning { helper.terminate() } // our own helper, by its handle: it ends before it opens anything
            self?.log.append("relaunch: the quit was refused; cmux keeps running")
            self?.abandonInstall()
        })
        NSApplication.terminateFromRunLoop()
    }

    /// Whether Sparkle itself holds a downloaded update (its install, not a relaunch, is the click).
    var hasStagedSparkleUpdate: Bool {
        if case .ready = sourcePhase { return true }
        return false
    }
}
