/// cmux's own account as Cloud auth exposes it (CmuxNextCloud.CloudAuth;
/// the App declares the conformance). Settings > Accounts reads and drives
/// the same sign-in the palette, the sidebar and the Cloud page use.
@MainActor
public protocol CmuxAccountSource: AnyObject {
    var isSignedIn: Bool { get }
    var accountEmail: String? { get }
    var accountName: String? { get }
    var accountProfileImageURL: String? { get }
    var isSigningIn: Bool { get }
    var signInWaitsInBrowser: Bool { get }
    var signInFailed: Bool { get }
    /// Whether the sign-in page may open in the default browser (``CmuxAccountState/opensInBrowser``).
    var signInOpensInBrowser: Bool { get }
    var signInNeedsWindow: Bool { get }
    func beginSignIn(selectAccount: Bool) -> Task<Bool, Never>
    func cancelSignIn()
    func continueSignInInBrowser() -> Bool
}

public extension CmuxAccountSource {
    var accountProfileImageURL: String? { nil }
    var signInOpensInBrowser: Bool { true }
    var signInNeedsWindow: Bool { false }
}

extension CmuxAccountState {
    /// The row's state from `source`: the signed-in account's display name, full email, and loaded
    /// profile picture (shared with the sidebar's profile control through ``AccountAvatarImages``),
    /// where a sign-in in progress stands (Switch Account runs while signed in), and whether the last
    /// one failed. `backend` is a dev build's Cloud backend line
    /// (`CloudRuntimeSelection.developerBackendLabel`: its tag's backend.json, a launch override or the picker's).
    @MainActor
    public init(_ source: some CmuxAccountSource, avatars: AccountAvatarImages = .shared,
                backend: String? = nil, signInBackend: String? = nil) {
        let name = source.isSignedIn ? Self.trimmed(source.accountName) : nil
        let email = source.isSignedIn ? Self.trimmed(source.accountEmail) : nil
        let avatar = source.isSignedIn ? avatars.dataURL(for: source.accountProfileImageURL) : nil
        self.init(signedIn: source.isSignedIn,
                  name: name,
                  label: email ?? name,
                  avatar: avatar,
                  signingIn: source.isSigningIn, waitingForBrowser: source.signInWaitsInBrowser,
                  failed: source.signInFailed,
                  opensInBrowser: source.signInOpensInBrowser, needsWindow: source.signInNeedsWindow, backend: backend, signInBackend: signInBackend)
    }

    private static func trimmed(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

extension CmuxAccountSource {
    /// Runs one gesture of cmux's row. `signOut` is the app's full sign-out;
    /// `refresh` re-reads the screen after a sign-in or a sign-out finishes.
    public func run(_ action: CmuxAccountAction, signOut: @escaping @MainActor () async -> Void,
                    refresh: @escaping @MainActor () -> Void) {
        switch action {
        case .signIn, .switchAccount:
            let attempt = beginSignIn(selectAccount: action == .switchAccount)
            // task-owner: one hosted sign-in; ends when the browser flow returns
            Task { if await attempt.value { refresh() } }
        case .cancelSignIn:
            cancelSignIn()
        case .continueInBrowser:
            _ = continueSignInInBrowser()
        case .signOut:
            // task-owner: one sign-out; the row follows Cloud auth's state
            Task {
                await signOut()
                refresh()
            }
        }
    }
}
