public import CmuxNextDaemon
import Foundation

/// The chat steps of Try another approach on the child machine's daemon: the app hands in that daemon's store and
/// endpoint; each step runs on a tab's own attachment, so the daemon pins it to that tab's chat.
extension CloudTryAnotherApproach {
    /// The tab of `store` that shows chat `session`, if it holds one.
    @MainActor
    public static func tab(showing session: String, in store: DaemonStore) -> TabModel? {
        store.workspaces.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs).first { $0.agentSession?.session == session }
    }

    /// Forks the chat `tab` shows through `throughSeq`, named `name`, and answers the fork's session.
    @MainActor
    public static func fork(_ tab: TabModel, throughSeq: Int, name: String,
                            endpoint: @escaping AgentSessionAttachClient.EndpointProvider) async throws -> String {
        try await onAttachment(of: tab, endpoint: endpoint) { attach in
            let forked = try await attach.fork(throughSeq: throughSeq, name: name)
            _ = try await attach.children()
            return forked.session
        }
    }

    /// Sends `prompt` to the child chat `session` as its own next prompt, once `store()` (the child machine's) holds the
    /// chat's tab, which the app opened just before (cmux#66587).
    @MainActor
    public static func prompt(child session: String, _ prompt: String, store: @escaping @MainActor @Sendable () -> DaemonStore?,
                              endpoint: @escaping AgentSessionAttachClient.EndpointProvider) async throws {
        let shown = { @MainActor @Sendable in store().flatMap { Self.tab(showing: session, in: $0) } }
        guard await CloudWait.holds(tries: 40, each: .milliseconds(250), redial: {}, until: { shown() != nil }),
              let tab = shown() else {
            throw NSError(domain: "cloud.tryAnotherApproach", code: 1, userInfo: [NSLocalizedDescriptionKey: "Child chat did not open"])
        }
        try await onAttachment(of: tab, endpoint: endpoint) { attach in
            _ = try await attach.prompt(id: UUID().uuidString.lowercased(), text: prompt)
        }
    }

    @MainActor
    private static func onAttachment<T: Sendable>(of tab: TabModel, endpoint: @escaping AgentSessionAttachClient.EndpointProvider,
                                                  _ body: (AgentSessionAttachClient) async throws -> T) async throws -> T {
        let attach = AgentSessionAttachClient(surface: tab.surface.rawValue, endpoint: endpoint)
        do {
            _ = try await attach.attach(afterSeq: nil, beforeSeq: nil, limit: 1, kinds: nil) { _, _ in }
            let answer = try await body(attach)
            await attach.close()
            return answer
        } catch {
            await attach.close()
            throw error
        }
    }
}
