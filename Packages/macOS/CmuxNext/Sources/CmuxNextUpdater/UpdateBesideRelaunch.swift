import AppKit
import CmuxNextCompat
import Foundation

/// The relaunch into the installed build beside this copy (RFD 0082 path 1), for one ``UpdaterService``
/// (``UpdaterService/beside``): the installed build restores its windows held invisible while this copy's stay on
/// screen, and only then does this copy quit (``UpdateBesideHandoff``).
@MainActor
public final class UpdateBesideRelaunch {
    /// The environment variable that turns the hand-off off (`CMUX_NEXT_UPDATE_HANDOFF=0`): every relaunch is the plain one.
    static let besideSwitch = "CMUX_NEXT_UPDATE_HANDOFF"
    /// The environment variable that opens the installed build without waiting for the pages' pictures (`=0`).
    static let picturesSwitch = "CMUX_NEXT_UPDATE_HANDOFF_PICTURES"

    private unowned let updater: UpdaterService
    /// Opens the installed build beside this copy (``relaunchInstalled(_:environment:)``) once the pages' pictures the build draws over
    /// its panes are saved (set by the App: ``UpdateWindowHandoff/saveBeforeBeside(then:)``); nil opens it at once.
    public var savesBeforeBeside: ((@escaping @MainActor () -> Void) -> Void)?
    /// Whether a relaunch into the installed build opens it beside this copy first (set by the App; RFD 0082 path 1,
    /// ``relaunchInstalled(_:environment:)``). Off for a bare updater (tests), so their relaunch stays the plain one.
    public var relaunchesBeside = false
    /// Whether the windows hold unsaved documents (set by the App): such a relaunch stays plain, so its quit asks on screen.
    public var hasUnsavedDocuments: (() -> Bool)?
    /// The relaunch under way opens the installed build beside this copy (``relaunchInstalled(_:environment:)``).
    /// A relaunch beside keeps the windows on screen until the installed build's are up: Sparkle's relaunch saves
    /// their pictures while they show instead of taking them off the screen (``UpdaterService/updaterWillRelaunchApplication()``).
    public internal(set) var relaunchesBesideNow = false

    init(updater: UpdaterService) { self.updater = updater }

    /// Relaunches into the installed build: beside this copy first when ``UpdateHandoffRules/plan(_:)`` says so (the
    /// installed build restores its windows held invisible while this copy's stay on screen, and only then does this
    /// copy quit; ``UpdateBesideHandoff``), else `plain`, the quit and relaunch. Restart to Update, `cmux app relaunch`
    /// and the simulated update relaunch come here; Sparkle's own install never does (it relaunches itself).
    func relaunchInstalled(_ plain: @escaping () -> Void, environment: [String: String] = ProcessInfo.processInfo.environment) {
        if UpdateBesideHandoff.current != nil {
            updater.log.append("relaunch beside: already under way")
            return
        }
        let plan = UpdateHandoffRules.plan(.init(disabled: !relaunchesBeside || environment[Self.besideSwitch] == "0",
                                                 hasBundle: Bundle.main.bundleURL.pathExtension == "app",
                                                 sparkleStaged: updater.hasStagedSparkleUpdate,
                                                 unsavedDocuments: hasUnsavedDocuments?() ?? false,
                                                 automatic: updater.automaticInstallInFlight))
        updater.log.append("relaunch: \(plan.beside ? "beside" : "plain") (\(plan.reason))")
        relaunchesBesideNow = plan.beside
        updater.updaterWillRelaunchApplication()
        guard plan.beside else { return plain() }
        // The installed build draws this copy's pages over its panes until they paint: it opens once they are saved.
        let open: @MainActor () -> Void = { [weak self] in self?.openBeside(plain, environment: environment) }
        // `CMUX_NEXT_UPDATE_HANDOFF_PICTURES=0` opens it at once, as before (the bench's `handoff-early` arm).
        if let saves = savesBeforeBeside, environment[Self.picturesSwitch] != "0" { saves(open) } else { open() }
    }

    private func openBeside(_ plain: @escaping () -> Void, environment: [String: String]) {
        let started = UpdateBesideHandoff.start(
            bundle: Bundle.main.bundleURL, environment: environment, log: { [weak self] in self?.updater.log.append($0) },
            fallBack: { [weak self] in
                self?.relaunchesBesideNow = false
                self?.updater.hidesForRelaunch?()
                plain()
            },
            hideAndQuit: { [weak self] in
                guard let self else { return }
                // A refused quit brings this copy's windows back (``UpdaterService/abandonInstall()``) and sends the installed build away.
                updater.onNextQuitRefused? { [weak self] in
                    UpdateBesideHandoff.current?.quitRefused()
                    self?.relaunchesBesideNow = false
                    self?.updater.abandonInstall()
                }
                updater.hidesForRelaunch?()
                NSApplication.terminateFromRunLoop()
            })
        if !started {
            relaunchesBesideNow = false
            updater.hidesForRelaunch?()
            plain()
        }
    }
}
