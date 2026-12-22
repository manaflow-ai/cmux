import CmuxNextActions
import CmuxNextServer

/// cmux server actions on this Mac (plans/cmux-next/server.md 13). DEV and
/// NIGHTLY: the menu bar item and its panels render the bundled CLI's
/// `server status`; the launch agent registers only in builds that carry the
/// server software and with the `server.agent.allowRegister` Debug Settings
/// switch on, and Stop Serving also reverts the helper's fixes and removes
/// the helper. Scripts use the Rust CLI's `cmux server …` verbs.
enum ServerHandlers {
    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        registry.bind("server.makeThisMacAServer", run: { _ in
            context.services.serverMenuBar.show()
            do throws(ServerLaunchAgent.Failure) {
                try ServerLaunchAgent.app().register()
            } catch {
                throw refusal(for: error)
            }
        })
        registry.bind("server.stopServing", run: { _ in
            context.services.serverMenuBar.hide()
            registry.track(Task { @MainActor in
                do throws(ServerStopServing.Failure) {
                    try await ServerStopServing.app().run()
                    return nil
                } catch {
                    return ActionWorkFailure(error.message)
                }
            })
        })
        registry.bind("server.showPanel", run: { _ in context.services.serverMenuBar.open(.panel) })
        registry.bind("server.showHealth", run: { _ in context.services.serverMenuBar.open(.health) })
        registry.bind("server.pairAnotherMachine", run: { invocation in
            // Minting an invite lets a machine ask to join the account: a person's run only. The
            // descriptor's person-only gate refuses every CLI, MCP, script, page and remote run first.
            guard ServerHeadlessApproval.allows(origin: invocation.origin) else {
                throw ActionFailure(message: RefusalStrings.text("refusal.server.inviteLocalOnly", "Pair machines from this Mac only."))
            }
            if !context.services.addDevice.openPairInvite(over: CloudHandlers.window(context)) { context.services.serverMenuBar.openInvite() }
        })
        registry.bind("server.addServer", run: { invocation in
            // No code: the sheet. A code may come only from an in-process person action; the
            // descriptor's person-only gate refuses every CLI, MCP, script, page and remote run.
            guard let code = invocation["code"]?.stringValue, !code.isEmpty else { return context.services.serverMenuBar.openAddServer() }
            guard ServerHeadlessApproval.allows(origin: invocation.origin) else {
                throw ActionFailure(message: RefusalStrings.text("refusal.server.pairLocalOnly", "Approve servers from this Mac only."))
            }
            let services = context.services
            registry.track(Task { @MainActor in
                let source = CloudPairingSource.app(feed: services.feed, auth: services.cloud.auth, cli: services.bundledCLI, chiefPlaced: { [weak services] in services?.home.refreshChiefTab() })
                let reject = await ServerHeadlessApproval.run(source: source, code: code, words: invocation["words"]?.stringValue,
                                                              name: invocation["name"]?.stringValue, runChief: invocation["chief"]?.boolValue,
                                                              messages: .init(wordsMissing: RefusalStrings.text("refusal.server.pairWordsMissing", "Pass the four words the server shows with the code."), wordsDiffer: RefusalStrings.text("refusal.server.pairWordsDiffer", "The words do not match that server. Nothing was approved."), notFound: RefusalStrings.text("refusal.server.pairNotFound", "No server is waiting with that code.")))
                return reject.map { ActionWorkFailure($0) }
            })
        })
    }

    private static func refusal(for failure: ServerLaunchAgent.Failure) -> ActionFailure {
        switch failure {
        case .notInBuild:
            ActionFailure(message: RefusalStrings.text("refusal.server.notInBuild", "This build does not include the server software yet."))
        case .devBuild:
            ActionFailure(message: RefusalStrings.text("refusal.server.devBuild",
                                                       "A dev build does not keep a server running after it quits: the server's state is shared by every build."))
        case .notReady:
            ActionFailure(message: RefusalStrings.text("refusal.server.notReady", "The server software is not ready in this build yet."))
        case .requiresApproval:
            ActionFailure(message: RefusalStrings.text("refusal.server.needsApproval", "Allow cmux in System Settings > Login Items, then try again."))
        case let .failed(reason):
            ActionFailure(message: RefusalStrings.format("refusal.server.registerFailed", "Could not start the server agent: %@", reason))
        }
    }
}
