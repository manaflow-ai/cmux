import Foundation
import Observation

/// The signed-in person.
public struct Account: Identifiable, Sendable, Equatable, Codable {
    public var id: String
    public var displayName: String
    public var email: String?

    public init(id: String, displayName: String, email: String? = nil) {
        self.id = id
        self.displayName = displayName
        self.email = email
    }
}

/// A team the account belongs to. Everything the app lists is scoped to the active team.
public struct Team: Identifiable, Sendable, Equatable, Codable {
    public var id: String
    public var name: String
    /// The account's own space, which nobody else can join.
    public var isPersonal: Bool
    /// `#RRGGBB`, or nil for the neutral fill.
    public var colorHex: String?
    /// The glyph on the team's avatar. Nil draws the name's first letter.
    public var glyph: String?

    public init(id: String, name: String, isPersonal: Bool = false, colorHex: String? = nil, glyph: String? = nil) {
        self.id = id
        self.name = name
        self.isPersonal = isPersonal
        self.colorHex = colorHex
        self.glyph = glyph
    }
}

/// Where the session is. `restoring` lasts from launch until the saved session is read; a screen
/// never guesses "signed out" during it.
public enum SessionState: Sendable, Equatable {
    case restoring
    case signedOut
    case signedIn(Account)

    public var account: Account? {
        if case let .signedIn(account) = self { account } else { nil }
    }
}

public enum SignInMethod: String, Sendable, CaseIterable, Identifiable {
    case apple, google, github, email

    public var id: String { rawValue }
}

/// What this build is, for Settings and bug reports.
public struct BuildInfo: Sendable, Equatable {
    public var version: String
    public var build: String
    /// The dev tag of a tagged dev build ("iosv2"), or nil for a release.
    public var tag: String?
    public var commit: String?

    public init(version: String, build: String, tag: String? = nil, commit: String? = nil) {
        self.version = version
        self.build = build
        self.tag = tag
        self.commit = commit
    }
}

/// Sign-in, sign-out and the account's teams.
///
/// Implementations are `@Observable`: a view that reads `state` or `teams` redraws when they change.
@MainActor
public protocol SessionService: AnyObject, Observable {
    var state: SessionState { get }
    /// The sign-in methods this build offers, in display order.
    var methods: [SignInMethod] { get }
    var teams: [Team] { get }
    var activeTeamID: Team.ID? { get }

    /// Signs in with a provider. Returns false when the person cancelled; throws when it failed.
    func signIn(with method: SignInMethod) async throws(UserFacingError) -> Bool
    /// Sends a sign-in code to an email address.
    func sendCode(to email: String) async throws(UserFacingError)
    /// Finishes an email sign-in with the code the person received.
    func verifyCode(_ code: String) async throws(UserFacingError)
    func selectTeam(_ id: Team.ID) async
    func signOut() async
}

extension SessionService {
    public var activeTeam: Team? { teams.first { $0.id == activeTeamID } }
}
