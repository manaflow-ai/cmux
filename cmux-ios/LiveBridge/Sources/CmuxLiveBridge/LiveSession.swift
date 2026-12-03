import CmuxDomain
import CmuxMobileAuth
import CmuxMobileModel
import Foundation
import Observation

/// `SessionService` over the old sign-in model (`CmuxMobileAuthModel`: the shared auth coordinator,
/// its keychain session, Apple / Google / GitHub / email code, and the account's teams).
///
/// The old model restores the saved session by itself when it is built, and a dev build launched
/// with `CMUX_MOBILE_STACK_*` signs itself in there; this adapter only mirrors the result.
@MainActor
@Observable
final class LiveSession: SessionService {
    private(set) var state: SessionState = .restoring
    let methods: [SignInMethod]
    private(set) var teams: [Team] = []
    private(set) var activeTeamID: Team.ID?

    @ObservationIgnored let auth: CmuxMobileAuthModel
    @ObservationIgnored private var tracking: Tracking?
    @ObservationIgnored private var teamLoad: Task<Void, Never>?
    @ObservationIgnored private var teamsAccountID: String?

    init(auth: CmuxMobileAuthModel) {
        self.auth = auth
        // The welcome screen's rule: Apple first, and only in a build signed for it.
        methods = (BuildCapabilities.current.appleSignIn ? [.apple] : []) + [.google, .github, .email]
        tracking = Tracking { [weak self] in self?.mirror() }
    }

    private func mirror() {
        let next: SessionState
        if !auth.isResolved {
            next = .restoring
        } else if auth.isSignedIn, let user = auth.user {
            next = .signedIn(Account(id: user.id, displayName: user.name, email: user.email))
        } else if auth.isSignedIn {
            // Signed in, the user record not read yet: still restoring, never "signed out".
            next = .restoring
        } else {
            next = .signedOut
        }
        if state != next { state = next }

        let accountID = next.account?.id
        if accountID != teamsAccountID {
            teamsAccountID = accountID
            teamLoad?.cancel()
            teamLoad = accountID == nil ? nil : Task { [auth] in await auth.loadTeams() }
        }
        let mapped = accountID == nil ? [] : (auth.teamsForDisplay() ?? []).map(Self.team)
        if teams != mapped { teams = mapped }
        let active = accountID == nil ? nil : auth.selectedTeamID
        if activeTeamID != active { activeTeamID = active }
    }

    private static func team(_ team: AppStore.AccountTeam) -> Team {
        Team(id: team.id, name: team.name, isPersonal: team.id.hasPrefix("personal-"))
    }

    func signIn(with method: SignInMethod) async throws(UserFacingError) -> Bool {
        let provider: CmuxMobileAuthModel.Provider
        switch method {
        case .apple: provider = .apple
        case .google: provider = .google
        case .github: provider = .github
        case .email:
            // Email is two steps (sendCode, verifyCode); there is no provider sheet to run.
            throw UserFacingError(title: "Enter your email to get a code", message: nil, isRetryable: false)
        }
        if await auth.signIn(with: provider) { return true }
        // The old model leaves no message after a cancel, and one after a failure.
        // Its message is already written for the person (offline, timed out, or "try again").
        guard let words = auth.errorMessage else { return false }
        auth.errorMessage = nil
        throw UserFacingError(title: "Couldn't sign in", message: words)
    }

    func sendCode(to email: String) async throws(UserFacingError) {
        do {
            try await auth.sendCode(to: email)
        } catch {
            throw UserFacingError.signIn(error, doing: "send the code")
        }
    }

    func verifyCode(_ code: String) async throws(UserFacingError) {
        do {
            try await auth.verifyCode(code)
        } catch {
            throw UserFacingError.signIn(error, doing: "sign in")
        }
    }

    func selectTeam(_ id: Team.ID) async {
        await auth.selectTeam(id)
    }

    func signOut() async {
        await auth.signOut()
    }
}
