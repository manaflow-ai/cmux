import Foundation

extension UpdaterService {
    /// How long `cmux app relaunch` waits after its answer before it quits, so the reply reaches
    /// the caller before the control socket closes. A palette or menu run has no caller waiting on a
    /// reply and quits at once (`replying: false`).
    static let relaunchAnswerLead: Duration = .milliseconds(300)

    /// The quit under way reopens this app (Restart cmux UI, Restart to Update, the language relaunch, a rollback): the
    /// quit tells acpmux to expect it, and a tagged DEV build's reaper keeps the helpers (`QuitCoordinator`).
    public var relaunchFollowsQuit: Bool { relaunchingForUpdate || rollbackQuitPending }

    /// Restart cmux UI (`relaunchKeepSessions`; `cmux app relaunch`. Leo, 2026-11-22: "approved ways to simply do the
    /// update and restart button's flow should be available"; Lawrence, 2026-12-03: "restart cmux UI ... just restarts
    /// swift portion, but ensures acpmux and cmux-tui dont die"): quits with Keep Sessions and opens the bundle
    /// installed now, the path Restart to Update takes for a build already on disk
    /// (``relaunchIntoInstalledBuild()``). A nightly replaced under a running app included. With
    /// `ifNewer`, it refuses unless the installed build is newer than the running one. Never a kill:
    /// the helper waits for this process to quit, then opens the bundle.
    public func relaunchAnswer(ifNewer: Bool, replying: Bool = true) -> Task<UpdateCommandAnswer, Never> {
        let running = identity.build
        guard relaunchInstalledBuild != nil else { return Task { .refused("this build cannot relaunch itself") } }
        // Sparkle installs a staged update as the app exits: an `open` of the bundle then would race its installer.
        guard !hasStagedSparkleUpdate else {
            return Task { .refused("an update is ready to install: Restart to Update installs it and keeps every session") }
        }
        guard let installed = readInstalledBuild() else { return Task { .refused("the app bundle on disk could not be read") } }
        let newer = InstalledBuildWatch.isNewer(installed.build, than: running)
        if ifNewer, !newer {
            return Task { .refused("the installed build \(installed.build) is not newer than the running build \(running)") }
        }
        log.append("relaunch: running \(running), installed \(installed.build); quitting with Keep Sessions")
        relaunchTimer.schedule(after: replying ? Self.relaunchAnswerLead : .zero) { @MainActor [weak self] in
            self?.relaunchKeepingSessions()
        }
        let fields: [String: UpdateAnswerField] = [
            "relaunching": .bool(true), "running_build": .string(running),
            "installed_build": .string(installed.build), "newer": .bool(newer),
        ]
        return Task { .answered(fields) }
    }
}
