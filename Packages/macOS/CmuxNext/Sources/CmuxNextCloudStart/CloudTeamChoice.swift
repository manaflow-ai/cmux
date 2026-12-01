public import CmuxNextCloud
import Foundation
import Observation

/// The team new Cloud machines and chats are made for (the `cloud.activeTeam` setting). Rust decides
/// (cmux-cloud-config `identity::cloud_team`, op `cloud_identity_cloud_team`): this carries the setting's value
/// and the account's facts to it and holds the token minted for its answer. No team chosen is the install's
/// own (personal) team: the install token as it is, so a person who never picks a team changes nothing.
/// This Mac's mesh routes never ask it (``CloudAuth/machineRoutesToken(identity:)`` stays in the personal team).
@MainActor
public final class CloudTeamChoice {
    private static var held: [ObjectIdentifier: CloudTeamChoice] = [:]
    private weak var auth: CloudAuth?
    /// The setting's value now; the app gives it once its settings exist (``follow(read:write:)``).
    private var setting: (@MainActor () -> String?)?
    /// The last team token, for the install token and team it was minted from.
    private var minted: (own: String, team: String, token: String, expiresAt: Date)?

    private init(auth: CloudAuth) { self.auth = auth }

    static func of(_ auth: CloudAuth) -> CloudTeamChoice {
        let key = ObjectIdentifier(auth)
        if let choice = held[key], choice.auth === auth { return choice }
        let choice = CloudTeamChoice(auth: auth)
        held[key] = choice
        return choice
    }

    /// The team to mint a Cloud token for, given the install token's own team; nil keeps the install token.
    private func team(installTeam: String?) -> String? {
        struct Request: Encodable { var setting: String?, installTeam: String?, managedStackTeam: String?, stackProjectId: String }
        struct Reply: Decodable { var team: String? }
        guard let auth else { return nil }
        let request = Request(setting: setting?(), installTeam: installTeam, managedStackTeam: auth.activeTeam.managedTeamID,
                              stackProjectId: auth.configuration.stackProjectID)
        return CloudStartCore().call("cloud_identity_cloud_team", request, as: Reply.self)?.team
    }

    /// The team Cloud calls go to now: the chosen one, else the install token's own.
    public func current(_ identity: MacInstallIdentity) async throws -> String? {
        let own = MacInstallIdentity.team(ofToken: try await identity.installToken())
        return team(installTeam: own) ?? own
    }

    /// The token Cloud calls go with: one minted for the chosen team (held until a minute before it expires, so a
    /// call does not mint each time), else `own`, the install's own token (read from `identity` when not given).
    public func token(_ identity: MacInstallIdentity, own given: String? = nil) async throws -> String {
        let own: String
        if let given { own = given } else { own = try await identity.installToken() }
        guard let team = team(installTeam: MacInstallIdentity.team(ofToken: own)) else { return own }
        if let minted, minted.own == own, minted.team == team, minted.expiresAt.timeIntervalSinceNow > 60 { return minted.token }
        let token = try await identity.installToken(team: team)
        struct Claims: Decodable { var expiresAt: Double? }
        if let expires = CloudStartCore().call("cloud_identity_token", ["token": token], as: Claims.self)?.expiresAt {
            minted = (own, team, token, Date(timeIntervalSince1970: expires))
        }
        return token
    }

    /// Wires the setting: `read` is its value now and `write` saves a new one. Switch Active Team (the account
    /// menu, the palette, Settings > Accounts) picks the Cloud team too, so the app has one active team.
    public func follow(read: @escaping @MainActor () -> String?, write: @escaping @MainActor (String) -> Void) {
        setting = read
        watch(write)
    }

    /// One observation of the active team's id; each change writes the setting and watches again.
    private func watch(_ write: @escaping @MainActor (String) -> Void) {
        withObservationTracking { _ = auth?.activeTeam.id } onChange: { [weak self] in
            Task { @MainActor in // task-owner: one hop back to the main actor per team switch; nothing waits on it
                guard let self, let active = self.auth?.activeTeam else { return }
                if let team = active.id {
                    write(active.rows.first(where: { $0.id == team })?.kind == .personal ? "personal" : team)
                }
                self.watch(write)
            }
        }
    }
}

extension CloudAuth {
    /// The team new Cloud machines and chats are made for (`cloud.activeTeam`).
    public var cloudTeam: CloudTeamChoice { CloudTeamChoice.of(self) }
}
