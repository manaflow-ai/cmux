import AppKit
import CmuxNextAgentPane
import CmuxNextEngine
import CmuxNextOnboarding
import Foundation

/// The first-run Agents step's agents, from the agent engine: each provider it knows (Claude Code,
/// Codex, Cursor, ...) with its real install, sign-in and version (`server.getConfig`; a recheck
/// runs `server.refreshProviders`). Sign In and Install open the engine's own Settings > Providers
/// page on that provider's card in a new agent tab, where the engine runs its sign-in and setup:
/// the app types no login and runs no installer of its own.
@MainActor
final class EngineAgentSignIns: AgentSignInSource {
    private weak var services: AppServices?
    private let rpc: EngineRPC
    /// The engine's instance id of each listed agent, by the agent's id on the step.
    private var instances: [String: String] = [:]

    /// The source for this app; nil in a build without the engine.
    static func make(services: AppServices) -> EngineAgentSignIns? {
        _ = services.agentTabs // the agent tabs resolve the engine
        guard let chats = EngineChats.shared else { return nil }
        return EngineAgentSignIns(services: services, rpc: chats.rpc)
    }

    private init(services: AppServices, rpc: EngineRPC) {
        self.services = services
        self.rpc = rpc
    }

    func agentSignIns(recheck: Bool) async -> [OnboardingAgent] {
        let list: Providers
        do {
            // The step is where the person sets agents up, so it starts the engine when it is not running.
            list = recheck
                ? try await rpc.call("server.refreshProviders", RefreshInput(fresh: true), as: Providers.self)
                : try await rpc.call("server.getConfig", EngineEmptyPayload(), as: Providers.self)
        } catch {
            EngineChats.logger.error("agent list read failed: \(String(describing: error), privacy: .public)")
            return []
        }
        let shown = (list.providers ?? []).compactMap(\.value).filter(\.listed).sorted { ($0.rank, $0.name) < ($1.rank, $1.name) }
        instances = Dictionary(shown.map { ($0.stepID, $0.instanceId) }, uniquingKeysWith: { first, _ in first })
        return shown.map { provider in
            OnboardingAgent(id: provider.stepID, name: provider.name, brand: provider.brand, auth: Self.auth(provider.auth?.status),
                            installed: provider.installed ?? false, version: provider.shownVersion)
        }
    }

    func signInAgent(_ id: String) async -> Bool {
        await openProviders(id) == nil
    }

    /// Install opens the provider's card too: the engine's page installs it. The step shows the line
    /// this returns beside the button, since nothing installed yet.
    func installAgent(_ id: String) async -> String? {
        await openProviders(id) ?? EngineChatStrings.installOnProvidersPage
    }

    func agentIcon(_ agent: OnboardingAgent, side: CGFloat) -> NSImage? { nil }

    /// The step's sign-in for the engine's `ServerProviderAuthStatus`.
    private static func auth(_ status: String?) -> OnboardingAgent.Auth {
        switch status {
        case "authenticated": .signedIn
        case "unauthenticated": .signedOut
        default: .unknown
        }
    }

    /// Opens the provider's card on the engine's providers page; nil when it opened, else why not.
    private func openProviders(_ id: String) async -> String? {
        guard let services else { return EngineChatStrings.noEngine }
        let path = EnginePageHandlers.providersPage(instance: instances[id] ?? id)
        if case .failure(let failure) = await EnginePageHandlers.openPage(path, context: AppActionContext(services: services), reveal: true) {
            return failure.message
        }
        return nil
    }

    // MARK: - Wire

    private nonisolated struct RefreshInput: Encodable, Sendable { let fresh: Bool }

    private nonisolated struct Providers: Decodable, Sendable {
        let providers: [Lossy<Provider>]?
    }

    /// One `ServerProvider`: the fields the step reads.
    private nonisolated struct Provider: Decodable, Sendable {
        nonisolated struct Auth: Decodable, Sendable { let status: String? }
        let instanceId: String
        let driver: String
        let displayName: String?
        let enabled: Bool?
        let installed: Bool?
        let version: String?
        let installedVersion: String?
        let availability: String?
        let auth: Auth?

        /// Drivers that are not an agent CLI on this Mac.
        static let hidden: Set<String> = ["remote", "unknown"]
        static let names = ["claudeAgent": "Claude Code", "codex": "Codex", "cursor": "Cursor"]
        static let order = ["claudeAgent", "codex", "cursor"]

        var listed: Bool { enabled != false && availability != "unavailable" && !Self.hidden.contains(driver) }
        var name: String { displayName ?? Self.names[driver] ?? driver }
        /// The mark id the step draws (`claude`, `codex`, `cursor`, ...).
        var brand: String { driver == "claudeAgent" ? "claude" : driver }
        /// The default instance is listed by its brand (the step's install pages are keyed by it).
        var stepID: String { instanceId == driver ? brand : instanceId }
        var rank: Int { Self.order.firstIndex(of: driver) ?? Self.order.count }
        var shownVersion: String? { installedVersion ?? version }
    }

    /// One array entry that decodes when it can (a provider a newer engine shapes differently is skipped).
    private nonisolated struct Lossy<Value: Decodable & Sendable>: Decodable, Sendable {
        let value: Value?
        init(from decoder: any Decoder) throws { value = try? Value(from: decoder) }
    }
}
