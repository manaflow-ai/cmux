/// Decides when the Cloud sign-out hooks (chat tail cache, device hub, peer tails) run.
///
/// The person's own Sign out runs them before the session goes, while its tokens still work. A
/// session that ends any other way (an expired refresh token, a sign-out on another device, a
/// cleared keychain) reaches only the signed-out observer, which used to skip them and left the
/// last account's chats and devices on screen. The gate makes every session end run them once.
struct CloudSignOutHookGate: Equatable, Sendable {
    private var ranForThisSession = false

    /// A session began (first sign-in, sign back in, an account or team switch).
    mutating func signedIn() { ranForThisSession = false }

    /// The person's Sign out is about to run the hooks itself.
    mutating func explicitSignOut() { ranForThisSession = true }

    /// The observer saw the account leave. True when the observer must run the hooks: a session
    /// was live (`wasSignedIn`; a launch that restores no session has nothing to clear) and no
    /// explicit sign-out ran them already.
    mutating func observedSignedOut(wasSignedIn: Bool) -> Bool {
        defer { ranForThisSession = false }
        return wasSignedIn && !ranForThisSession
    }
}
