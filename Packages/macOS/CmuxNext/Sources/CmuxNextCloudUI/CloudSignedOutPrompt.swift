public import AppKit
public import CmuxNextCloud
import CmuxNextCompat
import CmuxNextDesign

/// I29: never vanish silently. When the account's session ends on its own (revoked or expired, not the person's
/// Sign Out), the active window shows "cmux is signed out" with Sign In until signed in again, and every local
/// sign-out goes to `reportSignOut` (ending, fixed reason) for telemetry. The toast is a window overlay: it never
/// activates the app or takes focus. Sign In runs the normal Cloud sign-in.
public enum CloudSignedOutPrompt {
    /// The toast's id: replaced rather than stacked.
    public static let toastID = "cloud.signed-out"

    public static var message: String {
        String(localized: "cloud.signedOut.message", defaultValue: "cmux is signed out. Sign in to use Cloud and your iPhone.", table: "Cloud", bundle: .localizedModule)
    }
    public static var signIn: String {
        String(localized: "cloud.signedOut.signIn", defaultValue: "Sign In", table: "Cloud", bundle: .localizedModule)
    }

    /// Starts following `auth`. Ends with the returned task (cancel it).
    /// - Parameters:
    ///   - window: The window to show the toast in (the active one), nil while none is open.
    ///   - reportSignOut: Gets each sign-out's ending (`deliberate`, `session_ended`, `other`) and fixed reason.
    @MainActor
    public static func start(auth: CloudAuth, window: @escaping @MainActor () -> NSWindow?,
                             reportSignOut: @escaping @MainActor (_ ending: String, _ reason: String) -> Void) -> Task<Void, Never> {
        auth.observeSignOuts(reportSignOut)
        // task-owner: the caller holds and cancels it; reads only the auth state and the window.
        return Task { @MainActor in
            var gate = SignedOutPromptGate()
            var handle: CmuxToastHandle?
            for await state in ObservationStream({ (auth.sessionEndedOnItsOwn, window() != nil) }) {
                switch gate.next(sessionEnded: state.0, hasWindow: state.1) {
                case .none: break
                case .dismiss:
                    handle?.dismiss()
                    handle = nil
                case .show:
                    guard let host = window() else { break }
                    let toast = CmuxToast(id: toastID, message: message, action: CmuxToast.Action(title: signIn), duration: CmuxToast.untilClosed)
                    let shown = CmuxToastCenter.shared.show(toast, in: host)
                    // task-owner: one sign-in the person asked for; CloudAuth owns its flow.
                    shown.onAction = { Task { _ = await auth.signIn() } }
                    handle = shown
                }
            }
        }
    }
}
