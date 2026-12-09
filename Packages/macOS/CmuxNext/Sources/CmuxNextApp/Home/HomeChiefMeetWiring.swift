import CmuxHomeCore
import CmuxNextDaemon
import CmuxNextHome
import CmuxNextHomeEngine
import CmuxNextHomeModel
import Foundation

/// Meet Chief's app side for one Chief chat (HomeHostView): the startup check's reads (the model catalog and the
/// harness health, both from files, never a Keychain prompt), its sign-in and install, the rename, and where its
/// opening lines go.
@MainActor
enum HomeChiefMeetWiring {
    /// The Chief Meet Chief changes, with the app's harness services behind it.
    static func chief(services: AppServices, control: HomeChiefControl, conversation id: ConversationID) -> HomeChiefOnboardingChief {
        let harnesses = services.agentHarnesses
        let service = services.home
        return HomeChiefOnboardingChief(
            source: control.engineSource(),
            catalog: { [weak harnesses] () async -> CmuxNextDaemon.JSONValue? in
                guard let harnesses, let models = try? await harnesses.models() else { return nil }
                return await daemonJSON(models)
            },
            // `_acpmux/harness/health`: the daemon's last check, from files; no Keychain prompt.
            health: { [weak harnesses] () async -> CmuxNextDaemon.JSONValue? in
                guard let harnesses, let rows = try? await harnesses.health() else { return nil }
                return await daemonJSON(rows)
            },
            signIn: { [weak services] id in _ = await services?.onboarding.signInHarnesses.signInAgent(id) },
            // Claude Code and Codex: their vendors' installers (acpmux); Antigravity: its sign-in installs agy.
            install: { [weak services] id in
                guard let harnesses = services?.onboarding.signInHarnesses else { return }
                if id == HomeChiefOnboardingEngine.antigravity {
                    _ = await harnesses.signInAgent(id)
                } else if await harnesses.installAgent(id) == nil {
                    await harnesses.reloadAgents()
                }
            },
            rename: { [weak service] name in
                guard let service else { return .noConnection }
                return await service.renameChief(conversation: id.rawValue, to: name)
            })
    }

    /// The settings-side JSON as the daemon's `JSONValue`, re-coded on the global executor, never the main actor.
    @concurrent
    nonisolated static func daemonJSON<Value: Encodable & Sendable>(_ value: Value) async -> CmuxNextDaemon.JSONValue? {
        try? JSONDecoder().decode(CmuxNextDaemon.JSONValue.self, from: JSONEncoder().encode(value))
    }

    /// Stores Meet Chief's opening lines as Chief's first messages and marks the old welcome shown; nil for a cloud
    /// Chief, which keeps none.
    static func greet(services: AppServices, conversation id: ConversationID, intro: ChiefIntroStore) -> (@MainActor ([String]) async -> Void)? {
        let service = services.home
        guard !service.isCloudConversation(id) else { return nil }
        return { @MainActor [weak service] (lines: [String]) async -> Void in
            guard let service else { return }
            let connection: DaemonConnection? = service.chief.connection
            let stored = await service.chiefWelcome.importGreeting(lines, in: id, source: service.homeSource, connection: connection)
            if stored { intro.markShown(.welcome, for: id) }
        }
    }
}
