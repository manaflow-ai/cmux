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

    @ObservationIgnored private let auth: CmuxMobileAuthModel
    /// The old app's store: `LiveEnvironment` fills its teams from the sign-in model and the live
    /// data (the personal space, each team's color and glyph), so the list is read from there.
    @ObservationIgnored private let store: AppStore
    /// Makes a team the live data's active one (set by `LiveEnvironment`, which owns that data).
    @ObservationIgnored var onSelectTeam: (@MainActor (Team.ID) -> Void)?
    @ObservationIgnored private var tracking: Tracking?

    init(auth: CmuxMobileAuthModel, store: AppStore) {
        self.auth = auth
        self.store = store
        // The old welcome screen's rule: Apple first, and only in a build signed for it.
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
            // Signed in, the user's record not read yet: still restoring, never "signed out".
            next = .restoring
        } else {
            next = .signedOut
        }
        if state != next { state = next }

        let signedIn = next.account != nil
        let mapped = signedIn ? store.teams.map(Self.team) : []
        if teams != mapped { teams = mapped }
        let active = signedIn && !store.activeTeamID.isEmpty ? store.activeTeamID : nil
        if activeTeamID != active { activeTeamID = active }
    }

    private static func team(_ team: OldTeam) -> Team {
        var glyph: String?
        if case let .custom(character) = team.appearance.glyph { glyph = character }
        return Team(id: team.id, name: team.name, isPersonal: team.isPersonalSpace,
                    colorHex: team.appearance.isTransparent ? nil : team.appearance.colorHex, glyph: glyph)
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
        // The old model leaves no message after a cancel, and one written for the person after
        // a failure (offline, timed out, or "try again").
        guard let words = auth.errorMessage else { return false }
        auth.errorMessage = nil
        throw UserFacingError(title: "Couldn't sign in", message: words)
    }

    func sendCode(to email: String) async throws(UserFacingError) {
        do {
            try await auth.sendCode(to: email)
        } catch {
            throw UserFacingError.signIn(error, title: "Couldn't send the code")
        }
    }

    func verifyCode(_ code: String) async throws(UserFacingError) {
        do {
            try await auth.verifyCode(code)
        } catch {
            throw UserFacingError.signIn(error, title: "Couldn't sign in")
        }
    }

    func selectTeam(_ id: Team.ID) async {
        guard teams.contains(where: { $0.id == id }), id != activeTeamID else { return }
        onSelectTeam?(id)
        // The personal space is this phone's own choice; a team is kept with the account.
        guard !id.hasPrefix("personal-") else { return }
        await auth.selectTeam(id)
    }

    func signOut() async {
        await auth.signOut()
    }
}
