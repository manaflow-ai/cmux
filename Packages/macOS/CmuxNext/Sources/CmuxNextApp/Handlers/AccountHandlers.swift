import CmuxNextAccount
import CmuxNextActions
import CmuxNextDaemonService
import Foundation
import os

/// Sign In, Sign Out and Switch Active Team (kept from the Cloud handlers when Cloud machines left the app).
@MainActor
enum AccountHandlers {
    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        let account = context.services.account
        let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "app.account")
        let run: (String, @escaping @MainActor () async throws -> Void) -> Void = { label, work in
            // task-owner: one account call; it ends with the call.
            Task { do { try await work() } catch { logger.error("\(label, privacy: .public) failed: \(String(describing: error), privacy: .public)") } }
        }
        registry.bind("palette.auth.signIn") { _ in
            guard !account.isSignedIn else { throw ActionFailure(message: CloudStrings.alreadySignedIn) }
            run("sign in") { _ = await account.auth.signIn() }
        }
        registry.bind("palette.auth.signOut", unavailable: { account.isSignedIn ? nil : CloudStrings.signInFirst }) { _ in
            run("sign out") { await account.signOut() }
        }
        // Switch Active Team lists the teams as a Cmd-Shift-P step, the current one marked (its `team`
        // argument); the shortcut opens that step too. The switch goes through ActiveTeam, like
        // every other surface (Settings > Accounts has its own team menu).
        registry.bind("openTeamPicker", unavailable: { account.isSignedIn ? nil : CloudStrings.signInFirst }) { invocation in
            let active = account.auth.activeTeam
            // The team the `team` argument names, by id or name; nil when it is already the active one
            // (the rule the Cloud handlers crate had, `decide::team`).
            guard !active.teams.isEmpty else { throw ActionFailure(message: CloudStrings.noTeams) }
            let asked = invocation["team"]?.stringValue
            guard let team = active.teams.first(where: { $0.id == asked || $0.displayName == asked }) else {
                throw ActionFailure(message: CloudStrings.noSuchTeam(asked ?? ""), isNotFound: true)
            }
            guard team.id != active.id else { return } // the active team
            let id = team.id
            run("switch team") { try await active.select(id) }
        }
        let otherSuggestions = registry.argumentSuggestions
        registry.argumentSuggestions = { source in
            guard source == ActionSuggestions.cloudTeams else { return otherSuggestions?(source) ?? [] }
            return TeamRowText.suggestions(account.auth)
        }
        let otherState = registry.choiceState
        registry.choiceState = { action, target in
            action == "openTeamPicker" ? account.auth.teamID : otherState?(action, target)
        }
    }
}
