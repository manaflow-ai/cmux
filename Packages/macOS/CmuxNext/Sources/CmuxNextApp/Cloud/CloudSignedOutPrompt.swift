import AppKit
import CmuxNextCloud
import CmuxNextCompat
import CmuxNextCrashReporting
import CmuxNextDaemonService
import CmuxNextDesign

extension AppServices {
    /// The toast's id: one per window stack, replaced rather than stacked.
    static let signedOutToastID = "cloud.signed-out"

    /// I29: never vanish silently. Every local sign-out goes to telemetry (``SignOutEvent``: ending, fixed
    /// reason, bundle id), and when the account's session ended on its own (revoked or expired, not the
    /// person's Sign Out) the active window shows "cmux is signed out" with Sign In, until signed in again.
    /// The toast is a window overlay: it never activates the app or takes focus. Sign In runs the normal
    /// Cloud sign-in. Ends with the returned task.
    func startSignedOutPrompt() -> Task<Void, Never> {
        let auth = cloud.auth, reporter = crashReporting.reporter, bundleID = environment.launch.bundleID
        auth.observeSignOuts { ending, reason in
            reporter.reportSignOut(SignOutEvent(ending: ending, reason: reason, bundleID: bundleID))
        }
        return Task { [weak self] in
            var gate = SignedOutPromptGate()
            var handle: CmuxToastHandle?
            for await state in ObservationStream({ [weak self] in (auth.sessionEndedOnItsOwn, self?.windows.active?.window != nil) }) {
                guard let self else { return }
                switch gate.next(sessionEnded: state.0, hasWindow: state.1 || NSApp.mainWindow != nil) {
                case .none: break
                case .dismiss:
                    handle?.dismiss()
                    handle = nil
                case .show:
                    guard let window = self.windows.active?.window ?? NSApp.mainWindow else { break }
                    let toast = CmuxToast(id: Self.signedOutToastID, message: CloudStrings.signedOut,
                                          action: CmuxToast.Action(title: CloudStrings.signedOutSignIn), duration: CmuxToast.untilClosed)
                    let shown = CmuxToastCenter.shared.show(toast, in: window)
                    // task-owner: one sign-in the person asked for; CloudAuth owns its flow.
                    shown.onAction = { Task { _ = await auth.signIn() } }
                    handle = shown
                }
            }
        }
    }
}
