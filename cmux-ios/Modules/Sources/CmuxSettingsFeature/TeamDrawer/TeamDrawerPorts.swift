import CmuxDomain

// What the team drawer asks that `SessionService` and `MacDirectory` do not answer yet.
//
// These three protocols stand in for lines the domain ports are waiting for (the exact lines are
// in docs/team-drawer.md, "Waiting on the ports"). The drawer asks whether the session it was
// given answers each one (`session as? any TeamInvites`); a control whose answer is missing is
// left out, never drawn dead. When the lines land in `CmuxDomain`, this file goes and the drawer
// reads the port.

/// The Macs of each of the account's teams, for the presence dots under a team's name.
@MainActor
public protocol TeamMacPresence: AnyObject {
    /// One entry per Mac of the team that runs cmux, true when it is online. Nil: not known.
    func macPresence(of team: Team.ID) -> [Bool]?
}

/// Inviting someone to a team.
@MainActor
public protocol TeamInvites: AnyObject {
    /// Emails `email` an invitation to join the team.
    func invite(email: String, to team: Team.ID) async throws(UserFacingError)
}

/// Starting and joining teams.
@MainActor
public protocol TeamMembership: AnyObject {
    /// Creates a team and returns it. The drawer then switches to it.
    func createTeam(named name: String) async throws(UserFacingError) -> Team
    /// Joins the team an invite link is for.
    func joinTeam(inviteLink: String) async throws(UserFacingError)
}
