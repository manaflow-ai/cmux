public import CmuxAuthRuntime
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

    // What the session notice reads (CmuxNextCloudUI.CloudSessionNotice). Leo, 12-10: "i was also
    // slightly concerned about logging in and out as a cmux account new user type thing logged in or out."

    /// Why the last session ended (``AuthCoordinator/sessionEndReason``): the notice asks the
    /// person to sign in again when it ended by itself. Observable.
    public var sessionEndReason: AuthSessionEndReason? { coordinator.sessionEndReason }
    /// The last session ended by itself (expired, or refused by the server), not by the person's
    /// own Sign out, and the person has not dismissed it. Observable.
    public var sessionEndedBySelf: Bool { !isSignedIn && sessionEndReason?.endedBySelf == true }
    /// The person stays signed in from the cache with no answer from the server yet
    /// (``AuthCoordinator/isSessionUnverified``): offline at launch, or the last check timed out. Observable.
    public var isSessionUnverified: Bool { coordinator.isSessionUnverified }
    /// The person closed the "session expired" notice.
    public func dismissSessionEnd() { coordinator.dismissSessionEndReason() }
    /// Checks the kept session with the server again (the notice's Retry, coming back to the app):
    /// a timed-out earlier check no longer holds this one back.
    public func verifySession() async {
        await coordinator.supersedeTimedOutAuthPhases()
        await coordinator.revalidateSession()
    }
}
