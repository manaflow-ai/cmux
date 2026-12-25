import AppKit
import CmuxNextActions
import CmuxNextCloud
import CmuxNextCloudUI
import CmuxNextControl
import CmuxNextDaemonService
import CmuxNextDesign
import Foundation

// Account actions: sign in/out, team picker, and diagnostics.
extension CloudHandlers {
    static func bindAccount(into registry: ActionRegistry, context: AppActionContext, reason: @escaping @MainActor () -> String?) {
        let cloud = context.services.cloud
        bind("palette.auth.signIn", registry, reason: reason) { _ in
            guard !cloud.isSignedIn else { throw ActionFailure(message: CloudStrings.alreadySignedIn) }
            run("sign in", context) { _ = await cloud.auth.signIn() }
        }
        bind("palette.auth.signOut", registry, reason: { cloud.isSignedIn ? nil : CloudStrings.signInFirst }) { _ in
            run("sign out", context) { await cloud.signOut() }
        }
        bind("openTeamPicker", registry, reason: { cloud.isSignedIn ? nil : CloudStrings.signInFirst }) { invocation in
            let active = cloud.auth.activeTeam
            let facts: [String: Any] = ["teams": active.teams.map { ["id": $0.id, "name": $0.displayName] }, "active": active.id as Any,
                                        "team": invocation["team"]?.stringValue as Any]
            guard let id = try CloudHandlerRules().checked("cloud_handler_team", facts.compacted, valueKey: "select") as? String else { return }
            run("switch team", context) { try await active.select(id) }
        }
        let otherSuggestions = registry.argumentSuggestions
        registry.argumentSuggestions = { source in
            guard source == ActionSuggestions.cloudTeams else { return otherSuggestions?(source) ?? [] }
            return TeamRowText.suggestions(cloud.auth)
        }
        let otherState = registry.choiceState
        registry.choiceState = { action, target in
            action == "openTeamPicker" ? cloud.auth.teamID : otherState?(action, target)
        }
        let discovery = CloudMachineDiscovery(
            restore: { if cloud.auth.isRestoring { await cloud.auth.awaitRestored() } },
            scope: {
                let account = CloudDiagnosticsReport.Account(
                    backend: cloud.configuration.apiBaseURL.absoluteString, backendKind: String(describing: cloud.configuration.backend),
                    signedIn: cloud.isSignedIn, email: cloud.auth.user?.primaryEmail, teamID: cloud.auth.teamID,
                    teamName: cloud.auth.teams.first { $0.id == cloud.auth.teamID }?.displayName, unavailable: reason())
                return .init(account: account, userID: cloud.auth.user?.id, platformUserID: cloud.auth.platformUserID, released: context.design.releaseGate("cloudRelease"),
                             team: (try? cloud.auth.accessTokenTeam(requested: nil)) ?? nil, managed: cloud.auth.managedTeamID != nil)
            },
            appOp: cloud.appOps, teamCall: { cloud.sessionCall(team: $0) }, exec: { try await cloud.machineAPI.inTeam($2).exec($0, command: $1, timeoutMs: 25_000) }, held: { cloud.computerControl.heldRefusal($0, machine: $1) }, rules: CloudHandlerRules(), errorText: CloudStrings.errorText)
        discovery.install(into: registry, unavailable: reason, words: CloudHandlerRules.text) { CloudPresenter.show($0, summary: $1, details: $2, in: window(context)) }
    }
}
