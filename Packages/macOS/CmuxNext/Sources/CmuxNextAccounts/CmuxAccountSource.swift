/// cmux's own account as Cloud auth exposes it (CmuxNextCloud.CloudAuth;
/// the App declares the conformance). Settings > Accounts reads and drives
/// the same sign-in the palette, the sidebar and the Cloud page use.
@MainActor
public protocol CmuxAccountSource: AnyObject {
    var isSignedIn: Bool { get }
    var accountEmail: String? { get }
    var accountName: String? { get }
    var accountPlanID: String? { get }
    var isSigningIn: Bool { get }
    var signInWaitsInBrowser: Bool { get }
    var signInFailed: Bool { get }
    func beginSignIn(selectAccount: Bool) -> Task<Bool, Never>
    func cancelSignIn()
    func continueSignInInBrowser() -> Bool
}

extension CmuxAccountSource {
    public var accountPlanID: String? { nil }
}

extension CmuxAccountState {
    /// The row's state from `source`: the full account email (falling back to the account name)
    /// when signed in, where a sign-in in progress stands (Switch Account runs while signed in),
    /// and whether the last one failed. `backend` is a dev build's Cloud backend line
    /// (`CloudRuntimeSelection.developerBackendLabel`: its tag's backend.json, a launch override or the picker's).
    @MainActor
    public init(_ source: some CmuxAccountSource, backend: String? = nil, signInBackend: String? = nil, planID: String? = nil) {
        self.init(signedIn: source.isSignedIn,
                  label: source.isSignedIn ? Self.displayLabel(email: source.accountEmail, name: source.accountName) : nil,
                  signingIn: source.isSigningIn, waitingForBrowser: source.signInWaitsInBrowser,
                  failed: source.signInFailed, backend: backend, signInBackend: signInBackend,
                  planID: source.isSignedIn ? (planID ?? source.accountPlanID) : nil)
    }

    private static func displayLabel(email: String?, name: String?) -> String? {
        if let trimmed = email?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            return trimmed
        }
        if let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            return trimmed
        }
        return nil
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
