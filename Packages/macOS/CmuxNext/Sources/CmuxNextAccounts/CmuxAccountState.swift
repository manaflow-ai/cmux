public import Foundation

/// cmux's own account as the Accounts screen shows it: who is signed in,
/// and where a sign-in in progress stands. The App reads it from Cloud auth.
public struct CmuxAccountState: Equatable, Sendable {
    public var signedIn: Bool
    /// The signed-in account's display name (e.g. "Austin Wang"), if set.
    public var name: String?
    /// The signed-in account's email address (or display name when no email is present).
    public var label: String?
    /// The signed-in account's profile picture as a compact `data:image/png;base64,...` URL, once loaded.
    public var avatar: String?
    /// A sign-in is in progress (its popup or browser page is open).
    public var signingIn: Bool
    /// The sign-in waits in the default browser (it opened there, or the
    /// popup has been open a while): the screen offers to open it again.
    public var waitingForBrowser: Bool
    /// The last sign-in failed. The row says so in its own words: Cloud
    /// auth's reasons are not in this app's catalogs, and their diagnostic
    /// details stay in the log.
    public var failed: Bool
    /// Why cmux NIGHTLY did not sign this signed-out build in (`auth.session.request`: its refusal, or a request it
    /// took and never answered), in NIGHTLY's words. The row says the sign-in from NIGHTLY failed and why; a failed
    /// sign-in of the row's own (``failed``) is the newer news and wins.
    public var nightlySignInFailure: String?
    /// A dev build's Cloud backend, as the row's note shows it (`CloudRuntimeSelection.developerBackendLabel`):
    /// which backend this build talks to, and whether a launch or the tag's `backend.json` chose it. Nil in
    /// release and RC builds, which never show it.
    public var backend: String?
    /// What Sign In signs in to ("Signs in to cmux.com", "Signs in to Development backend · dev-abc.cmux.dev"),
    /// the line under the signed-out row's Sign In; nil shows none.
    public var signInBackend: String?

    public init(signedIn: Bool, name: String? = nil, label: String? = nil, avatar: String? = nil,
                signingIn: Bool = false, waitingForBrowser: Bool = false, failed: Bool = false,
                nightlySignInFailure: String? = nil, backend: String? = nil, signInBackend: String? = nil) {
        self.nightlySignInFailure = nightlySignInFailure
        self.backend = backend
        self.signInBackend = signInBackend
        self.signedIn = signedIn
        self.name = name
        self.label = label
        self.avatar = avatar
        self.signingIn = signingIn
        self.waitingForBrowser = waitingForBrowser
        self.failed = failed
    }

    public static let signedOut = CmuxAccountState(signedIn: false)

    /// `name@example.com` as `n…@e…`, the way provider accounts show.
    public static func mask(_ email: String?) -> String? {
        guard let email, let at = email.firstIndex(of: "@") else { return nil }
        let name = email[..<at], domain = email[email.index(after: at)...]
        guard let first = name.first, let host = domain.first else { return nil }
        return "\(first)…@\(host)…"
    }
}

/// The gestures on cmux's own row of the Accounts screen.
public enum CmuxAccountAction: String, Equatable, Sendable {
    case signIn, cancelSignIn, continueInBrowser, switchAccount, signOut
}
