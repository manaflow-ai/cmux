public import CmuxNextDaemon
public import Foundation

/// A composer Cloud send's agent, warmed on its machine before the chat's page asks for it (cmux#45953).
///
/// The page starts the chat's agent at its first send (`agent-session-start`), after the copy, the chat's workspace and
/// tab, the folder's trust and the page's own load; the harness's start then ran cold, after all of them (3.4 to 4.3 s
/// on a fresh machine, cmux#45842's measurements), because acpmux never served a pooled agent to a start that carries the
/// owner's model credential. As soon as the tab exists and the copied folder is trusted, the start sends the machine's daemon
/// `agent-session-prewarm` with the start's own values (folder, agent, model, mode, permission mode and the chat's launch
/// credential, read as the start reads them); acpmux warms that agent beside the page's load, and the start that
/// follows takes it. A machine whose daemon does not serve it, a prewarm that fails, or a start that ends up different
/// (another agent or model picked) starts cold, as before: the prewarm decides nothing and nothing waits for it.
public struct CloudAgentPrewarm: Sendable, Equatable {
    /// Launch inputs supplied by the credential reader.
    public struct Credential: Sendable, CustomStringConvertible, CustomReflectable {
        let env: [String: String]
        let endpoint: AgentSessionAttachClient.LaunchEndpoint?
        let harness: String?
        let model: String?
        let connection: String?

        public init(env: [String: String], endpoint: AgentSessionAttachClient.LaunchEndpoint?,
                    harness: String?, model: String?, connection: String? = nil) {
            (self.env, self.endpoint, self.harness, self.model, self.connection) = (env, endpoint, harness, model, connection)
        }

        public var description: String { "CloudAgentPrewarm.Credential" }
        public var customMirror: Mirror { Mirror(self, children: [Mirror.Child]()) }
    }

    /// The start's folder; nil for a start with no folder, which the machine runs in the chat's own `~/chats/<id>`: the
    /// prewarm then makes that folder and warms the agent there (``AgentSessionAttachClient/prewarmChatFolderCapability``).
    public let cwd: String?
    public let harness: String?
    public let model: String?
    public let mode: String?
    /// The start's Claude auth choice (own machine login or team route), which keys the warmed agent; nil for none.
    public let claudeAuth: AgentSessionAttachClient.ClaudeAuth?

    /// What the chat's first start will run: the seed's agent, model and mode in the folder `cwd`. Nil when there is
    /// nothing to warm: a daemon that does not serve the verb (`served`, ``AgentSessionAttachClient/prewarmCapability``),
    /// a folder that is not absolute, or no folder on a daemon that cannot warm the chat's own `~/chats/<id>`
    /// (`servesChatFolder`, ``AgentSessionAttachClient/prewarmChatFolderCapability``).
    /// A start with a Claude auth choice is warmed only where the daemon keys by it (`servesClaudeAuth`,
    /// ``AgentSessionAttachClient/prewarmClaudeAuthCapability``).
    public init?(cwd: String?, harness: String?, model: String?, mode: String?, served: Bool, servesChatFolder: Bool = false,
                 claudeAuth: AgentSessionAttachClient.ClaudeAuth? = nil, servesClaudeAuth: Bool = false) {
        guard served, claudeAuth == nil || servesClaudeAuth else { return nil }
        if let cwd {
            guard cwd.hasPrefix("/") else { return nil }
        } else if !servesChatFolder {
            return nil
        }
        (self.cwd, self.harness, self.model, self.mode, self.claudeAuth) = (cwd, harness, model, mode, claudeAuth)
    }

    /// The prewarm of a start of `cwd`, `harness`, `model` and `mode` on a daemon that serves what `supports` answers, begun
    /// with nothing waiting for it (``begin(surface:endpoint:ownerLink:permissionMode:credentials:done:)``); nothing when
    /// there is nothing to warm there. `done` gets the outcome and its time, for the log.
    public static func begin(cwd: String?, harness: String?, model: String?, mode: String?, claudeAuth: AgentSessionAttachClient.ClaudeAuth? = nil,
                             supports: (String) -> Bool, surface: UInt64,
                             endpoint: @escaping AgentSessionAttachClient.EndpointProvider, ownerLink: @escaping AgentSessionAttachClient.OwnerLink, permissionMode: String?,
                             credentials: @escaping @MainActor @Sendable () async throws -> Credential?, done: @escaping @Sendable (String) -> Void) {
        guard let prewarm = served(cwd: cwd, harness: harness, model: model, mode: mode, claudeAuth: claudeAuth, supports: supports) else { return }
        let began = ContinuousClock.now
        prewarm.begin(surface: surface, endpoint: endpoint, ownerLink: ownerLink, permissionMode: permissionMode, credentials: credentials) { outcome in
            done("\(outcome) in \(CloudStartSteps.milliseconds(began.duration(to: .now))) ms")
        }
    }

    /// The prewarm of a start of `cwd`, `harness`, `model` and `mode` on a daemon that serves what `supports` answers; nil when there is
    /// nothing to warm there.
    public static func served(cwd: String?, harness: String?, model: String?, mode: String?, claudeAuth: AgentSessionAttachClient.ClaudeAuth? = nil,
                              supports: (String) -> Bool) -> CloudAgentPrewarm? {
        CloudAgentPrewarm(cwd: cwd, harness: harness, model: model, mode: mode, served: supports(AgentSessionAttachClient.prewarmCapability),
                          servesChatFolder: supports(AgentSessionAttachClient.prewarmChatFolderCapability),
                          claudeAuth: claudeAuth, servesClaudeAuth: supports(AgentSessionAttachClient.prewarmClaudeAuthCapability))
    }

    /// ``send(surface:endpoint:ownerLink:permissionMode:credentials:)`` with nothing waiting for it: `credentials` reads the chat's
    /// launch credential as the start reads it (never spending it), and `done` gets the outcome for the log.
    public func begin(surface: UInt64, endpoint: @escaping AgentSessionAttachClient.EndpointProvider, ownerLink: @escaping AgentSessionAttachClient.OwnerLink,
                      permissionMode: String?, credentials: @escaping @MainActor @Sendable () async throws -> Credential?,
                      done: @escaping @Sendable (String) -> Void) {
        // task-owner: one hint, never awaited by the start; it ends with its answer
        Task {
            do {
                let credential = try await credentials()
                done(await send(surface: surface, endpoint: endpoint, ownerLink: ownerLink, permissionMode: permissionMode, credentials: credential))
            } catch {
                done("credential unavailable")
            }
        }
    }

    /// Sends the prewarm for the chat tab `surface` over the owner answer of its link (`ownerLink`), with the start's
    /// `permissionMode` and the chat's launch `credentials`; answers what happened, for the log (never a value sent).
    public func send(surface: UInt64, endpoint: @escaping AgentSessionAttachClient.EndpointProvider, ownerLink: @escaping AgentSessionAttachClient.OwnerLink,
                     permissionMode: String?, credentials: Credential?) async -> String {
        await send(surface: surface, endpoint: endpoint, ownerLink: ownerLink, permissionMode: permissionMode, credentials: credentials, trustCopied: false).outcome
    }

    /// ``send(surface:endpoint:ownerLink:permissionMode:credentials:)`` that first records the trust of the copied folder ``cwd`` on the
    /// machine when `sourceTrusted` holds, over the same call (``AgentSessionAttachClient/prewarmTrustCapability``): one owned connection
    /// where the start made two, the trust then the prewarm. Answers the outcome for the log and whether the trust was recorded; when it
    /// was not (an untrusted source, an older daemon, a refusal, a prewarm not sent), the caller records it itself, as before.
    public func sendTrustingCopy(sourceTrusted: Bool, surface: UInt64, endpoint: @escaping AgentSessionAttachClient.EndpointProvider, ownerLink: @escaping AgentSessionAttachClient.OwnerLink,
                                 permissionMode: String?, credentials: Credential?) async -> (outcome: String, trusted: Bool) {
        let answer = await send(surface: surface, endpoint: endpoint, ownerLink: ownerLink, permissionMode: permissionMode, credentials: credentials, trustCopied: sourceTrusted && cwd != nil, workspaceKey: nil)
        return (answer.outcome, answer.trusted)
    }

    /// Sends an early prewarm keyed by `workspaceKey` (before the chat tab exists, ``AgentSessionAttachClient/prewarmEarlyCapability``)
    /// so trust and agent boot overlap with workspace/tab creation.
    public func sendEarly(workspaceKey: String, sourceTrusted: Bool, endpoint: @escaping AgentSessionAttachClient.EndpointProvider, ownerLink: @escaping AgentSessionAttachClient.OwnerLink,
                          permissionMode: String?, credentials: Credential?) async -> (outcome: String, accepted: Bool, trusted: Bool) {
        await send(surface: 0, endpoint: endpoint, ownerLink: ownerLink, permissionMode: permissionMode, credentials: credentials, trustCopied: sourceTrusted && cwd != nil, workspaceKey: workspaceKey)
    }

    private func send(surface: UInt64, endpoint: @escaping AgentSessionAttachClient.EndpointProvider, ownerLink: @escaping AgentSessionAttachClient.OwnerLink,
                      permissionMode: String?, credentials: Credential?, trustCopied: Bool, workspaceKey: String? = nil) async -> (outcome: String, accepted: Bool, trusted: Bool) {
        let client = AgentSessionAttachClient(surface: surface, endpoint: endpoint), outcome: String
        var accepted = false
        var trusted = false
        do {
            let answer = try await client.prewarmAnswer(cwd: cwd, harness: credentials?.harness ?? harness, ownerLink: ownerLink, model: credentials?.model ?? model,
                                                    permissionMode: permissionMode, startMode: mode,
                                                    // A Claude auth choice carries no delivered credential, as its start sends none.
                                                    credentials: claudeAuth == nil ? credentials?.env : nil, launchEndpoint: claudeAuth == nil ? credentials?.endpoint : nil,
                                                    credentialConnection: claudeAuth == nil ? credentials?.connection : nil,
                                                    claudeAuth: claudeAuth, trustCopied: trustCopied, workspaceKey: workspaceKey)
            accepted = answer.accepted
            trusted = answer.trusted
            outcome = (accepted ? "accepted" : "not accepted") + (trustCopied ? (trusted ? ", folder trusted" : ", folder trust left to the start") : "")
        } catch {
            outcome = "not sent (\(String(describing: error)))"
        }
        await client.close() // its one connection
        return (outcome, accepted, trusted)
    }
}

/// The copy's preflight of a send's folder (`start-chat-preflight`, a read: no machine, nothing sent), begun as the start
/// begins so it runs beside Cloud first use's read rather than after it (cmux#45953). The start takes its answer only for
/// the folder it then checks (``root``); anything else runs its own.
public struct CloudStartPreflight: Sendable {
    public let root: String
    /// The CLI that reads it (a later read of another folder runs on it too).
    public let cli: CloudMoveCLI
    private let answer: Task<CloudMoveCLI.StartChatPreflight, Never>

    public init(root: String, cli: CloudMoveCLI) {
        (self.root, self.cli) = (root, cli)
        // task-owner: the start that made it awaits it (``answer(_:root:cli:)``) or cancels it (``cancel()``)
        answer = Task { await cli.startChatPreflightAnswer(local: root) }
    }

    public func cancel() { answer.cancel() }

    /// The preflight's answer for `root`: `early`'s when it is for that folder, else a run of its own.
    public static func answer(_ early: CloudStartPreflight?, root: String, cli: CloudMoveCLI) async -> CloudMoveCLI.StartChatPreflight {
        if let early, early.root == root {
            // Cancelling the send ends the early read too, never waits it out.
            return await withTaskCancellationHandler { await early.answer.value } onCancel: { early.cancel() }
        }
        return await cli.startChatPreflightAnswer(local: root)
    }
}
