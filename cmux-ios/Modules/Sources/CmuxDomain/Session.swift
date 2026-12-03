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
    /// One entry per Mac of the team that runs cmux, true when the Mac is online. Nil: the
    /// adapter does not know this team's Macs, and a team row then shows no presence line.
    public var macsOnline: [Bool]?

    public init(
        id: String, name: String, isPersonal: Bool = false, colorHex: String? = nil, glyph: String? = nil,
        macsOnline: [Bool]? = nil
    ) {
        self.id = id
        self.name = name
        self.isPersonal = isPersonal
        self.colorHex = colorHex
        self.glyph = glyph
        self.macsOnline = macsOnline
    }
}

/// What a session can do with teams beyond listing and switching. A screen leaves out the
/// controls of a capability the session lacks.
public struct TeamCapabilities: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    /// Invite someone to a team by email.
    public static let invite = TeamCapabilities(rawValue: 1 << 0)
    /// Create a team, and join one with an invite link.
    public static let membership = TeamCapabilities(rawValue: 1 << 1)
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

    /// How far the first read of `teams` has got. A screen never says "No teams" while loading.
    /// Default: `.loaded`.
    var teamsPhase: LoadPhase { get }
    /// What this session can do with teams. Default: nothing.
    var teamCapabilities: TeamCapabilities { get }
    /// Emails `email` an invitation to join the team. Default: throws "Couldn't send the invitation".
    func invite(email: String, to team: Team.ID) async throws(UserFacingError)
    /// Creates a team and returns it; the caller switches to it with `selectTeam`. Default: throws
    /// "Couldn't create the team".
    func createTeam(named name: String) async throws(UserFacingError) -> Team
    /// Joins the team an invite link is for. Default: throws "That invite link didn't work".
    func joinTeam(inviteLink: String) async throws(UserFacingError)
}

extension SessionService {
    public var activeTeam: Team? { teams.first { $0.id == activeTeamID } }

    public var teamsPhase: LoadPhase { .loaded }
    public var teamCapabilities: TeamCapabilities { [] }

    // A session offers these (``teamCapabilities``) only once it has them; until then no screen
    // calls them, and a call says so instead of pretending the change was made.
    public func invite(email: String, to team: Team.ID) async throws(UserFacingError) {
        throw UserFacingError(title: "Couldn't send the invitation", isRetryable: false)
    }

    public func createTeam(named name: String) async throws(UserFacingError) -> Team {
        throw UserFacingError(title: "Couldn't create the team", isRetryable: false)
    }

    public func joinTeam(inviteLink: String) async throws(UserFacingError) {
        throw UserFacingError(title: "That invite link didn't work", isRetryable: false)
    }
}
