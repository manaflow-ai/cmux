import CmuxNextDaemon
import Foundation

/// A composer Cloud start's copied folder, trusted on its machine by the agent's prewarm itself
/// (``AgentSessionAttachClient/prewarmTrustCapability``): one owned call where the start made two, the trust (awaited before
/// the chat's page shows) and then the prewarm on a connection of its own. The prewarm's launch credential is read beside
/// the workspace and tab's creation (``EarlyCredential``), so the one call goes out as soon as the tab exists.
public struct CloudStartTrustBeside {
    public init() {}
    public typealias Read = @MainActor @Sendable (_ chat: String) async throws -> CloudAgentPrewarm.Credential?

    /// The chat's launch credential for its prewarm, read as the start reads it (never spent): the pick `choice` when it names a
    /// connection, else the chat's own pick on `machine`. Throws `CancellationError` once `sameAccount` is false.
    @MainActor public static func reader(_ credentials: CloudAgentCredentials, choice: CloudSetup.Choice, machine: String, harness: String?, model: String?,
                                         sameAccount: @escaping @MainActor @Sendable () -> Bool) -> Read {
        { chat in
            guard sameAccount() else { throw CancellationError() }
            let credential = try await (choice.connectionID != nil
                ? credentials.launchCredentialOrMachineRoute(for: choice, harness: harness, model: model)
                : credentials.launchCredential(chat: chat, machine: machine, harness: harness, model: model))
            guard sameAccount() else { throw CancellationError() }
            return credential.map { .init(env: $0.env, endpoint: $0.endpoint, harness: $0.harness, model: $0.model ?? model, connection: credentials.credentialBinding($0) ?? $0.connectionID) }
        }
    }

    /// Whether a start may trust its folder on the prewarm: a copy of a folder this Mac trusts (`trusted`), in an absolute
    /// folder, with a prewarm to send (`prewarm`), on a daemon that records the trust on it. Otherwise the start trusts the
    /// folder, then prewarms, as before.
    public static func applies(trusted: Bool, cwd: String?, prewarm: Bool, supports: (String) -> Bool) -> Bool {
        trusted && prewarm && cwd?.hasPrefix("/") == true && supports(AgentSessionAttachClient.prewarmTrustCapability)
    }

    /// The credential read begun now for a start ``applies(trusted:cwd:prewarm:supports:)`` holds for; nil otherwise.
    @MainActor public static func early(_ prewarm: CloudAgentPrewarm?, trusted: Bool, supports: (String) -> Bool, read: @escaping @MainActor @Sendable () async throws -> CloudAgentPrewarm.Credential?) -> EarlyCredential? {
        applies(trusted: trusted, cwd: prewarm?.cwd, prewarm: prewarm != nil, supports: supports) ? EarlyCredential(read: read) : nil
    }

    /// The copied folder's trust and the chat's agent prewarm, once its tab exists: as one call when `early` already read the
    /// credential and the daemon records the trust on the prewarm; else the trust (awaited), then the prewarm begun with nothing
    /// waiting for it (cmux#45953), as before. `log` gets each prewarm's outcome, never a value sent.
    @MainActor public static func trustAndPrewarm(_ prewarm: CloudAgentPrewarm?, early: EarlyCredential?, cwd: String?, trusted: Bool, surface: UInt64,
                                                  endpoint: @escaping AgentSessionAttachClient.EndpointProvider, ownerLink: @escaping AgentSessionAttachClient.OwnerLink,
                                                  permissionMode: String?, read: @escaping @MainActor @Sendable () async throws -> CloudAgentPrewarm.Credential?,
                                                  log: @escaping @Sendable (String) -> Void) async {
        if let prewarm, case .success(let credential)? = early?.result {
            let began = ContinuousClock.now
            let answer = await prewarm.sendTrustingCopy(surface: surface, endpoint: endpoint, ownerLink: ownerLink, permissionMode: permissionMode, credentials: credential)
            log("\(answer.outcome) in \(CloudStartSteps.milliseconds(began.duration(to: .now))) ms, one call")
            if answer.trusted { return }
        }
        await AgentSessionAttachClient.trustCopiedFolder(cwd, sourceTrusted: trusted, surface: surface, ownerLink: ownerLink, endpoint: endpoint)
        guard let prewarm else { return }
        let began = ContinuousClock.now
        // A read begun beside the open answers for this chat too (same pick, same machine); else it is read now.
        prewarm.begin(surface: surface, endpoint: endpoint, ownerLink: ownerLink, permissionMode: permissionMode, credentials: { [early] in
            if case .success(let credential)? = early?.result { return credential }
            return try await read()
        }) { log("\($0) in \(CloudStartSteps.milliseconds(began.duration(to: .now))) ms") }
    }

    /// The prewarm's launch credential, read from the moment it is made; ``result`` is nil until the read ends. The start
    /// takes it only when it has ended by the time the tab exists, and never waits for it.
    @MainActor
    public final class EarlyCredential {
        public private(set) var result: Result<CloudAgentPrewarm.Credential?, any Error>?
        private var task: Task<Void, Never>?

        public init(read: @escaping @MainActor @Sendable () async throws -> CloudAgentPrewarm.Credential?) {
            // task-owner: the start that made it; cancelled when the start's open returns (``cancel()``)
            task = Task { @MainActor [weak self] in
                let result: Result<CloudAgentPrewarm.Credential?, any Error>
                do { result = .success(try await read()) } catch { result = .failure(error) }
                guard !Task.isCancelled else { return }
                self?.result = result
            }
        }

        public func cancel() { task?.cancel() }
    }
}
