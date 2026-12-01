/// The team new Cloud machines and chats are made for (the `cloud.activeTeam` setting). Rust decides
/// (cmux-cloud-config `identity::cloud_team`, op `cloud_identity_cloud_team`); this only carries the setting's
/// value and the account's facts to it. Nil is the install's own (personal) team: the install token as it is,
/// so a person who never picks a team changes nothing. This Mac's mesh routes never ask it
/// (``CloudAuth/machineRoutesToken(identity:)`` stays in the personal team).
@MainActor
public final class CloudTeamChoice {
    /// The setting's value now; the app sets it once its settings exist (``follow(read:write:)``). Unset reads as personal.
    public var setting: (@MainActor () -> String?)?
    /// Weak: the active team owns this (``ActiveTeam/cloudTeam``). With none, every answer is the install's own team.
    private weak var active: ActiveTeam?
    /// The sign-in project the account's team ids belong to (``CloudAuth/cloudTeam`` gives it).
    var stackProjectID: String?

    public init(active: ActiveTeam) { self.active = active }

    /// The team to mint a Cloud token for, given the install token's own team; nil keeps the install token.
    public func team(installTeam: String?) -> String? {
        struct Request: Encodable { var setting: String?, installTeam: String?, managedStackTeam: String?, stackProjectId: String }
        struct Reply: Decodable { var team: String? }
        guard let active, let stackProjectID else { return nil }
        let request = Request(setting: setting?(), installTeam: installTeam, managedStackTeam: active.managedTeamID,
                              stackProjectId: stackProjectID)
        return CloudStartCore().call("cloud_identity_cloud_team", request, as: Reply.self)?.team
    }

    /// The team Cloud calls go to now: the chosen one, else the install token's own.
    public func current(_ identity: MacInstallIdentity) async throws -> String? {
        let own = MacInstallIdentity.team(ofToken: try await identity.installToken())
        return team(installTeam: own) ?? own
    }

    /// The token Cloud calls go with: one minted for the chosen team, else the install's own.
    public func token(_ identity: MacInstallIdentity) async throws -> String {
        let own = try await identity.installToken()
        return try await identity.cloudToken(team: team(installTeam: MacInstallIdentity.team(ofToken: own)))
    }

    /// Wires the setting: `read` is its value now and `write` saves a new one. Switch Active Team (the account
    /// menu, the palette, Settings > Accounts) picks the Cloud team too, so the app has one active team.
    public func follow(read: @escaping @MainActor () -> String?, write: @escaping @MainActor (String) -> Void) {
        setting = read
        active?.onSelected = { [weak self] team in
            guard let active = self?.active else { return }
            let personal = active.rows.first(where: { $0.id == team })?.kind == .personal
            write(personal ? "personal" : team)
        }
    }
}

extension CloudAuth {
    /// The team new Cloud machines and chats are made for (`cloud.activeTeam`), for this account's sign-in project.
    public var cloudTeam: CloudTeamChoice {
        let choice = activeTeam.cloudTeam
        choice.stackProjectID = configuration.stackProjectID
        return choice
    }
}
