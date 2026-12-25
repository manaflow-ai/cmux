public import CmuxNextActions
import Foundation

extension AccountsModel {
    /// Create Team… (`accounts.createTeam`: the palette, `cmux accounts create-team`, MCP): Settings > Accounts' own
    /// Create Team (first-time user walkthrough 2026-12-01: the palette had Invite to Team and Switch Active Team, no
    /// Create Team). A name creates the team at once, which becomes the active team, and answers its id and name;
    /// none opens Settings > Accounts (`showAccounts`) at the new team's name field.
    public func createTeamEffect(_ invocation: ActionInvocation, showAccounts: () throws -> Void) -> ActionEffect {
        let name = (invocation["name"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            do { try showAccounts() } catch { return .refused(error.localizedDescription) }
            return .applied(result: { _ = await self.perform(.team(.new)); return .success(["status": .string("needs-name")]) })
        }
        return .applied(result: {
            if let failure = await self.perform(.team(.create(name: name))) { return .failure(ActionWorkFailure(failure)) }
            return .success(["status": .string("created"), "team": .string(self.services.activeTeam?.id ?? ""), "name": .string(name)])
        })
    }

    /// Why Create Team… is off: signed out (the palette greys it, the CLI answers this).
    public static func createTeamUnavailable(signedIn: Bool, signInFirst: () -> String = { "Sign in to use Cloud machines." }) -> String? { signedIn ? nil : signInFirst() }
}
