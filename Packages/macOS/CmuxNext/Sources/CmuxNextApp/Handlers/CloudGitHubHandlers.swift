import AppKit
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextCloud
import CmuxNextCompat
import CmuxNextDaemonService
import CmuxNextPages; import CmuxNextSettings

/// Set Up GitHub on This Machine (`cmux cloud setup-github --target machine:<id>`): the cmux GitHub
/// App's helper by default (CloudGitHubSetup), the machine's own sign-in as the fallback, over
/// ``CloudHandlers``' machine resolution, runs and results (its own type: CloudHandlers is at the
/// god-type limit).
enum CloudGitHubHandlers {
    static func bind(into registry: ActionRegistry, context: AppActionContext, reason: @escaping @MainActor () -> String?) {
        let cloud = context.services.cloud
        CloudHandlers.bind("cloudSetupGitHub", registry, context, reason: reason) { invocation in
            // A CLI, MCP or script run names its machine (#23155); a person's may mean the one they see.
            let session = try CloudHandlers.machine(invocation, context)
            guard session.allows(.exec) else { throw ActionFailure(message: CloudStrings.execUnavailable(session.machineID)) }
            // A nested perform inside a CLI run is built with the user origin: the enclosing
            // run's scope decides too, so only `--focus` (or a person) opens the browser.
            let opensBrowser = invocation.allowsViewChange && ActionRunScope.viewChangeAllowed()
            // The cmux GitHub App by default, plus this Mac's own gh login when `cloud.useMyGitHubLogin` is enabled.
            let setUp: @MainActor (CloudGitHubSetup.GitIdentity, CloudGitHubApp) async throws -> CloudGitHubSetup.Reading = { identity, app in
                let carryOn = CloudNewWorkspaceSetting.useMyGitHubLogin(context.services.settings), policyOff = CloudNewWorkspaceSetting.useMyGitHubLoginPolicyOff(context.services.settings), api = cloud.machineAPI, id = session.machineID; async let carry: Void = { _ = await api.carryGitHubLogin(id, if: carryOn, policyOff: policyOff) }(); let reading = try await CloudGitHubSetup.run(identity, app: app, machine: id, on: api); await carry; return reading
            }
            guard CloudHandlers.origin(of: invocation) == .user else {
                // The caller is the confirmation: it named the machine. It reads the code from the
                // result; the browser opens only when the run asked for focus.
                return CloudHandlers.result("set up GitHub on Cloud machine", context) {
                    let identity = try CloudGitHubSetup.validated(await CloudGitHubSetup.localIdentity())
                    let app = await cloud.gitHubApp()
                    let reading = try await setUp(identity, app)
                    if opensBrowser, reading.outcome.deviceCode != nil { openVerificationPage() }
                    return reading.fields
                }
            }
            CloudHandlers.runTracked("set up GitHub on Cloud machine", context) {
                let identity = try CloudGitHubSetup.validated(await CloudGitHubSetup.localIdentity())
                let checked = await cloud.gitHubApp(), connect = [.notConnected, .needsReauth, .linking, .error].contains(checked) // the team's App first: Connect GitHub, never the machine's own sign-in
                let go = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
                    CloudPresenter.confirm(CloudStrings.gitHubConfirmTitle(session.machine.title), connect ? CloudStrings.gitHubConnectBody : confirmBody(identity, app: checked),
                                           button: connect ? CloudStrings.gitHubConnect : CloudStrings.gitHubSetUp, identifier: "cmux.dialog.cloud.setupGitHub",
                                           in: CloudHandlers.window(context)) { done.resume(returning: $0) }
                }
                guard go else { return }
                var app = checked
                if connect {
                    switch AgentPaneGitHubConnect(await context.services.accounts.github.connectResult()) {
                    case .opened: return // the installation page is open in the browser; Set Up again once it is done
                    case .alreadyConnected: app = .ready // connected meanwhile: set up through the App now
                    case let refused: return CloudPresenter.show(CloudStrings.gitHubSetupTitle, refused.message, failed: true, in: CloudHandlers.window(context))
                    }
                }
                let reading = try await setUp(identity, app)
                // The person clicked Set Up: one browser page, with the code on the clipboard to paste.
                if let code = reading.outcome.deviceCode {
                    CloudPresenter.copy(code)
                    openVerificationPage()
                }
                CloudPresenter.show(CloudStrings.gitHubSetupTitle, CloudGitHubSetup.summary(reading.outcome, fallback: reading.fallback),
                                    in: CloudHandlers.window(context))
            }
        }
    }

    /// What Set Up will do: the App's helper, else the machine's own sign-in with the reason first.
    static func confirmBody(_ identity: CloudGitHubSetup.GitIdentity, app: CloudGitHubApp) -> String {
        let check: String = switch app {
        case .ready: "ready"
        case .notConnected, .needsReauth, .linking, .error: "notConnected" // each is Connect GitHub (the rules know one)
        case .notConfigured: "notConfigured"
        case .unknown: "unknown"
        }
        let facts: [String: Any] = ["name": identity.name as Any, "email": identity.email as Any, "app": check]
        let parts = CloudHandlerRules().ask("cloud_handler_github_confirm", facts.compacted)?["parts"] as? [Any] ?? []
        return parts.map { CloudHandlerRules.text(CloudHandlerRules.decodeSaid($0)) }.joined(separator: " ")
    }

    /// GitHub's device page (a constant, never a URL the machine printed), in a cmux tab (`browser.openSignInPagesInCmux`).
    private static func openVerificationPage() {
        guard let url = URL(string: CloudGitHubSetup.verificationURI) else { return }
        LinkRouter.shared.open(url)
    }
}
