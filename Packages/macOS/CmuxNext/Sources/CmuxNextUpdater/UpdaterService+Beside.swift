import AppKit
import CmuxNextCompat
import Foundation

extension UpdaterService {
    /// The environment variable that turns the hand-off off (`CMUX_NEXT_UPDATE_HANDOFF=0`): every relaunch is the plain one.
    static let besideSwitch = "CMUX_NEXT_UPDATE_HANDOFF"
    /// The environment variable that opens the installed build without waiting for the pages' pictures (`=0`).
    static let picturesSwitch = "CMUX_NEXT_UPDATE_HANDOFF_PICTURES"

    /// Relaunches into the installed build: beside this copy first when ``UpdateHandoffRules/plan(_:)`` says so (the
    /// installed build restores its windows held invisible while this copy's stay on screen, and only then does this
    /// copy quit; ``UpdateBesideHandoff``), else `plain`, the quit and relaunch. Restart to Update, `cmux app relaunch`
    /// and the simulated update relaunch come here; Sparkle's own install never does (it relaunches itself).
    func relaunchInstalled(_ plain: @escaping () -> Void, environment: [String: String] = ProcessInfo.processInfo.environment) {
        if UpdateBesideHandoff.current != nil {
            log.append("relaunch beside: already under way")
            return
        }
        let plan = UpdateHandoffRules.plan(.init(disabled: !relaunchesBeside || environment[Self.besideSwitch] == "0",
                                                 hasBundle: Bundle.main.bundleURL.pathExtension == "app",
                                                 sparkleStaged: hasStagedSparkleUpdate,
                                                 unsavedDocuments: hasUnsavedDocuments?() ?? false,
                                                 automatic: automaticInstallInFlight))
        log.append("relaunch: \(plan.beside ? "beside" : "plain") (\(plan.reason))")
        relaunchesBesideNow = plan.beside
        updaterWillRelaunchApplication()
        guard plan.beside else { return plain() }
        // The installed build draws this copy's pages over its panes until they paint: it opens once they are saved.
        let open: @MainActor () -> Void = { [weak self] in self?.openBeside(plain, environment: environment) }
        // `CMUX_NEXT_UPDATE_HANDOFF_PICTURES=0` opens it at once, as before (the bench's `handoff-early` arm).
        if let saves = savesBeforeBeside, environment[Self.picturesSwitch] != "0" { saves(open) } else { open() }
    }

    private func openBeside(_ plain: @escaping () -> Void, environment: [String: String]) {
        let started = UpdateBesideHandoff.start(
            bundle: Bundle.main.bundleURL, environment: environment, log: { [weak self] in self?.log.append($0) },
            fallBack: { [weak self] in
                self?.relaunchesBesideNow = false
                self?.hidesForRelaunch?()
                plain()
            },
            hideAndQuit: { [weak self] in
                guard let self else { return }
                // A refused quit brings this copy's windows back (``abandonInstall()``) and sends the installed build away.
                onNextQuitRefused? { [weak self] in
                    UpdateBesideHandoff.current?.quitRefused()
                    self?.relaunchesBesideNow = false
                    self?.abandonInstall()
                }
                hidesForRelaunch?()
                NSApplication.terminateFromRunLoop()
            })
        if !started {
            relaunchesBesideNow = false
            hidesForRelaunch?()
            plain()
        }
    }
}
