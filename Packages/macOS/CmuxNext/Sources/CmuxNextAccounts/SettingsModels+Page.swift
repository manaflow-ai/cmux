public import AppKit
public import CmuxNextAgentPane
public import CmuxNextCloud
import CmuxNextCompat
import CmuxNextWakeups
public import CmuxNextPages
public import CmuxNextSettings
public import Foundation

/// The Settings page's `cmux.settings.models.*` (webviews/src/pages/settings/ops.ts): `state` (after the
/// first read), `run`, and the `changed` stream, which watches acpmux's changes while a page shows the card.
extension SettingsModels: PageProvider {
    public func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        switch op {
        case "cmux.settings.models.state": return await loadedState()
        case "cmux.settings.models.run": return try await run(params, context: context)
        default: throw PageError.unknownOp(op)
        }
    }

    public func subscribe(_ stream: String, filter: JSONValue, context: PageCallContext,
                          onEvent: @escaping @MainActor (JSONValue) -> Void) async throws -> PageSubscription {
        guard stream == "cmux.settings.models.changed" else { throw PageError.unknownOp(stream) }
        beginWatching()
        let initial = state
        // task-owner: SettingsModels.subscribe: one event per change of the card's state; the subscription's cancel ends it.
        let task = Task { [weak self] in
            var last = initial
            for await value in ObservationStream({ [weak self] in self?.state ?? .null }) where value != last {
                last = value
                onEvent(value)
            }
        }
        // The subscription holds the card's model until it ends; its end may come off the main actor.
        return PageSubscription { [self] in
            task.cancel()
            MainDelivery().run { self.endWatching() }
        }
    }

    /// The app's Settings > Models: acpmux at `environment`, the Settings browser for sign-in,
    /// `models.spreadUsage` through `settings`' one writer, and the
    /// active team (none for the personal team) with its keys and policy.
    public static func live(environment: @escaping @MainActor () async -> AcpmuxEnvironment?,
                            settings: SettingsController, activeTeam: @escaping @MainActor () -> ActiveTeam?,
                            agentKeys: TeamAgentKeys, policy: TeamModelsPolicy, cloudClaudeApproval: CloudClaudeApproval,
                            openSignInPage: @escaping @MainActor (URL, String) async -> Bool,
                            openClaudeCallback: CloudClaudeMachine.CallbackOpener? = nil,
                            closeSignInPage: @escaping @MainActor (String) -> Void) -> SettingsModels {
        let models = SettingsModels(
            environment: environment, keys: KeychainModelKeyStore(environment: environment),
            openURL: { _ in },
            team: {
                guard !agentKeys.isPersonal, let team = activeTeam()?.team else { return nil }
                return (team.id, team.displayName)
            },
            agentKeys: agentKeys, policy: policy,
            spreadSetting: { ModelsSettings(root: settings.snapshot.root).spreadUsage },
            writeSpreadSetting: { on in
                let value: JSONValue? = on == ModelsSettings.spreadUsageDefault ? nil : .bool(on)
                try await settings.setSetting(at: ModelsSettings.spreadUsagePath, to: value, by: .user)
            }, cloudClaudeApproval: cloudClaudeApproval)
        models.presentSignInPage = openSignInPage
        models.presentClaudeCallback = openClaudeCallback
        models.dismissSignInPage = closeSignInPage
        return models
    }

    /// The Cloud chat's own connector (Set up Cloud's buttons, ``connectInPlace(_:)``): no page, no team
<<<<<<< Updated upstream
    /// keys; a sign-in page opens in the app's own browser (`openSignInPage`; nil when no window has a
    /// pane to open it beside, cmux#63349), else the person's.
=======
    /// keys; a sign-in page opens in the app's own browser (`openSignInPage`), else the person's.
>>>>>>> Stashed changes
    public static func cloudSetup(environment: @escaping @MainActor () -> AcpmuxEnvironment?,
                                  openSignInPage: @escaping @MainActor (URL) async -> (@MainActor () -> Void)?) -> SettingsModels {
        SettingsModels(environment: environment, keys: KeychainModelKeyStore(environment: environment),
                       openURL: { NSWorkspace.shared.openInBackground($0) },
                       harnesses: SettingsHarnesses(environment: environment, openTerminal: { _ in false }, openSignInPage: { url, _ in await openSignInPage(url) }))
    }

    /// ``CloudSetup/run`` for the app: Set up Claude and Continue with ChatGPT connect in place, with no
    /// Settings window and no terminal (Leo, 2026-11-25: one button, done when the chat starts; the
    /// card's spinner is the progress). An acpmux that cannot, and the other buttons, `openSettings`.
    public static func cloudSetupRun(environment: @escaping @MainActor () -> AcpmuxEnvironment?,
                                     openSignInPage: @escaping @MainActor (URL) async -> (@MainActor () -> Void)?,
                                     changed: @escaping @MainActor () -> Void,
                                     openSettings: @escaping @MainActor (CloudSetup.Action) -> Void) -> @MainActor (CloudSetup.Action) async -> Void {
        let connector = cloudSetup(environment: environment, openSignInPage: openSignInPage)
        connector.onConnections = changed
        return { action in
            if action == .setUpClaude || action == .connectChatGPT, await connector.connectInPlace(action.rawValue) { return }
            openSettings(action)
        }
    }

    /// The app's mirror of `models.spreadUsage` into acpmux for its whole life: one push per change, from any
    /// writer (Settings, the palette, `cmux settings`, MCP). Cancel the task to end it.
    public static func mirrorSpread(settings: @escaping @MainActor @Sendable () -> SettingsController?,
                                    environment: @escaping @MainActor () -> AcpmuxEnvironment?) -> Task<Void, Never> {
        // task-owner: the caller (AccountsService.spreadMirror) keeps it for the app's life.
        Task {
            for await on in ObservationStream({ ModelsSettings(root: settings()?.snapshot.root ?? .null).spreadUsage }) {
                guard let environment = environment() else { continue }
                await pushSpread(on, environment: environment)
            }
        }
    }
}
