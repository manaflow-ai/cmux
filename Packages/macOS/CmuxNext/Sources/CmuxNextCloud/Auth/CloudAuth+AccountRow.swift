import CmuxAuthRuntime
import Foundation

// What cmux's own row of Settings > Accounts reads from Cloud auth
// (CmuxNextAccounts.CmuxAccountSource; the App declares the conformance).
extension CloudAuth {
    /// The signed-in person's email address, shown in full on Settings > Accounts.
    public var accountEmail: String? { user?.primaryEmail }
    /// The signed-in person's display name, shown as the account title on Settings > Accounts.
    public var accountName: String? { user?.displayName }
    /// The signed-in person's profile picture URL, if any.
    public var accountProfileImageURL: String? { user?.profileImageURL }
    /// A sign-in is in progress (its popup or browser page is open).
    public var isSigningIn: Bool { browserSignIn.isPresentingSignIn }
    /// The sign-in waits in the default browser, or the popup has been open a while.
    public var signInWaitsInBrowser: Bool { browserSignIn.signInIsSlow }
    /// The last sign-in failed (its reason and detail stay in the flow's log).
    public var signInFailed: Bool { browserSignIn.lastFailure != nil }
    /// Whether the sign-in page may open in the default browser (``CloudConfiguration/callbackComesBack(info:)``).
    public var signInOpensInBrowser: Bool { configuration.callbackComesBack() }
    /// The last sign-in found no cmux window for its page, and the default browser may not show it.
    public var signInNeedsWindow: Bool { !signInOpensInBrowser && browserSignIn.lastFailure == .browserSignInFailed("browser_open_failed") }
}
