import Foundation

extension AccountsPageState {
    /// cmux's own row: the account, where a sign-in stands, and its buttons
    /// (by id: `cmux.signIn`, `cmux.cancelSignIn`, `cmux.continueInBrowser`,
    /// `cmux.switchAccount`, `cmux.signOut`).
    public struct Cmux: Encodable, Equatable, Sendable {
        public let title: String
        /// The signed-in user's display name (e.g. "Austin Wang"), or nil when signed out / unset.
        public let name: String?
        public let detail: String?
        /// The signed-in user's profile picture as a compact `data:image/png;base64,...` URL, once loaded.
        public let avatar: String?
        /// Up to two initials for the signed-in user's circular fallback avatar (matches the sidebar),
        /// or nil when signed out.
        public let initials: String?
        public let status: String
        /// `success`, `attention`, `neutral` or `quiet` (the status dot).
        public let statusKind: String
        public let busy: Bool
        public let buttons: [Button]
        /// A hint while the sign-in waits in the browser.
        public let note: String?
        public let error: String?
        /// Signed out: what Sign In signs in to ("Signs in to cmux.com"), the line under the button.
        public var signInBackend: String?
    }
}

extension AccountsModel {
    static func cmuxRow(_ account: CmuxAccountState) -> AccountsPageState.Cmux {
        typealias Button = AccountsPageState.Button
        func button(_ action: CmuxAccountAction, _ title: String, destructive: Bool = false) -> Button {
            Button(id: "cmux.\(action.rawValue)", title: title, disabled: false, help: nil, destructive: destructive)
        }
        let nightly = account.signedIn ? nil : account.nightlySignInFailure.map(AccountsStrings.cmuxNightlySignInFailed)
        let error = account.failed ? AccountsStrings.cmuxSignInFailed : nightly
        let backend = account.backend.map(AccountsStrings.cmuxBackend)
        let name = account.signedIn ? account.name : nil
        let detail = account.signedIn && account.label != name ? account.label : nil
        let avatar = account.signedIn ? account.avatar : nil
        let initials = account.signedIn ? (name ?? account.label).map(Self.accountInitials) : nil
        if account.signingIn {
            return .init(title: AccountsStrings.cmuxTitle, name: name, detail: detail, avatar: avatar, initials: initials,
                         status: AccountsStrings.cmuxSigningIn,
                         statusKind: "neutral", busy: true,
                         buttons: [button(.continueInBrowser, AccountsStrings.cmuxOpenInBrowser),
                                   button(.cancelSignIn, AccountsStrings.cancel)],
                         note: account.waitingForBrowser ? AccountsStrings.cmuxFinishInBrowser : nil, error: nil)
        }
        if account.signedIn {
            return .init(title: AccountsStrings.cmuxTitle, name: name, detail: detail, avatar: avatar, initials: initials,
                         status: AccountsStrings.cmuxSignedIn,
                         statusKind: "success", busy: false,
                         buttons: [button(.switchAccount, AccountsStrings.cmuxSwitchAccount),
                                   button(.signOut, AccountsStrings.cmuxSignOut, destructive: true)],
                         note: backend, error: error)
        }
        return .init(title: AccountsStrings.cmuxTitle, name: nil, detail: nil, avatar: nil, initials: nil,
                     status: AccountsStrings.cmuxSignedOut,
                     statusKind: error != nil ? "attention" : "quiet", busy: false,
                     buttons: [button(.signIn, AccountsStrings.signInToCmux)],
                     note: backend, error: error, signInBackend: account.signInBackend)
    }

    /// Up to two initials: the first letters of the first and last words ("Austin Wang" is "AW"),
    /// of an email's local part ("austin@manaflow.ai" is "A"), else "?". Matches ``SidebarAvatar/initials(for:)``.
    static func accountInitials(for name: String) -> String {
        let local = name.contains("@") ? String(name.prefix { $0 != "@" }) : name
        let words = local.split(whereSeparator: \.isWhitespace).compactMap(\.first)
        guard let first = words.first else { return "?" }
        let letters = words.count > 1 ? [first, words[words.count - 1]] : [first]
        return String(letters).uppercased()
    }
}

extension AccountsStrings {
    static var cmuxTitle: String { text("accounts.cmux.title", "cmux Account") }
    static var cmuxSignedIn: String { text("accounts.status.signedIn", "Signed in") }
    static var cmuxSignedOut: String { text("accounts.cmux.signedOut", "Signed out") }
    static var cmuxSigningIn: String { text("accounts.cmux.signingIn", "Signing in…") }
    static var cmuxFinishInBrowser: String {
        text("accounts.cmux.finishInBrowser", "Finish signing in in your browser. If no page opened, choose Open in Browser.")
    }
    static var cmuxOpenInBrowser: String { text("accounts.cmux.openInBrowser", "Open in Browser") }
    static var cmuxSwitchAccount: String { text("accounts.cmux.switchAccount", "Switch Account…") }
    static var cmuxSignOut: String { text("accounts.cmux.signOut", "Sign Out") }
    static var cmuxSignInFailed: String { text("accounts.cmux.signInFailed", "Sign-in did not finish. Try again.") }
    /// cmux NIGHTLY's refusal of this build's sign-in request: `reason` is NIGHTLY's own words.
    static func cmuxNightlySignInFailed(_ reason: String) -> String {
        String(format: text("accounts.cmux.nightlySignInFailed", "Sign-in from cmux NIGHTLY failed: %@"), reason)
    }
    /// A dev build's Cloud backend line: `label` is an origin, then where it came from.
    static func cmuxBackend(_ label: String) -> String {
        String(format: text("accounts.cmux.backend", "Cloud backend: %@"), label)
    }
}
