public import CmuxNextDaemon
import Foundation
import os

private let cloudTrustBesideLogger = Logger(subsystem: "com.cmuxterm.app.next", category: "cloud.start")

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

    /// Whether a start can fire `agent-session-prewarm` before the workspace and tab exist (``AgentSessionAttachClient/prewarmEarlyCapability``),
    /// overlapping folder trust and agent boot with workspace/tab creation.
    public static func appliesEarly(cwd: String?, prewarm: Bool, supports: (String) -> Bool) -> Bool {
        prewarm && cwd?.hasPrefix("/") == true && supports(AgentSessionAttachClient.prewarmEarlyCapability)
    }

    /// Work begun beside workspace and tab creation: either a full early prewarm (and folder trust when `trusted`) on a daemon that serves
    /// ``AgentSessionAttachClient/prewarmEarlyCapability``, or an ``EarlyCredential`` prefetch for older daemons.
    @MainActor
    public final class EarlyStart {
        fileprivate let prewarmTask: Task<(accepted: Bool, trusted: Bool), Never>?
        fileprivate let credential: EarlyCredential?
        private var detached = false

        fileprivate init(prewarmTask: Task<(accepted: Bool, trusted: Bool), Never>) {
            self.prewarmTask = prewarmTask
            self.credential = nil
        }

        fileprivate init(credential: EarlyCredential) {
            self.prewarmTask = nil
            self.credential = credential
        }

        func detach() { detached = true }

        public func cancel() {
            guard !detached else { return }
            prewarmTask?.cancel()
            credential?.cancel()
        }
    }

    /// Starts early prewarm (or credential prefetch on older daemons) beside workspace/tab creation.
    @MainActor public static func begin(_ prewarm: CloudAgentPrewarm?, workspaceKey: String, trusted: Bool, supports: (String) -> Bool,
                                        endpoint: @escaping AgentSessionAttachClient.EndpointProvider, ownerLink: @escaping AgentSessionAttachClient.OwnerLink,
                                        permissionMode: String?, sameAccount: @escaping @MainActor @Sendable () -> Bool = { true },
                                        read: @escaping @MainActor @Sendable () async throws -> CloudAgentPrewarm.Credential?,
                                        log: @escaping @Sendable (String) -> Void) -> EarlyStart? {
        if let prewarm, !workspaceKey.isEmpty, appliesEarly(cwd: prewarm.cwd, prewarm: true, supports: supports) {
            let trustCopied = trusted && supports(AgentSessionAttachClient.prewarmTrustCapability)
            // task-owner: the EarlyStart that made it; cancelled when open exits unless awaited or detached in finish
            let task = Task<(accepted: Bool, trusted: Bool), Never> { @MainActor in
                guard !Task.isCancelled, sameAccount() else { return (false, false) }
                let credential: CloudAgentPrewarm.Credential?
                do {
                    credential = try await read()
                } catch {
                    log("credential unavailable, early")
                    return (false, false)
                }
                guard !Task.isCancelled, sameAccount() else { return (false, false) }
                let began = ContinuousClock.now
                let answer = await prewarm.sendEarly(workspaceKey: workspaceKey, sourceTrusted: trustCopied, endpoint: endpoint, ownerLink: ownerLink, permissionMode: permissionMode, credentials: credential)
                log("\(answer.outcome) in \(CloudStartSteps.milliseconds(began.duration(to: .now))) ms, early")
                return (answer.accepted, answer.trusted)
            }
            return EarlyStart(prewarmTask: task)
        }
        return early(prewarm, trusted: trusted, supports: supports, read: read).map(EarlyStart.init(credential:))
    }

    /// Finishes the work started by ``begin(_:workspaceKey:trusted:supports:endpoint:ownerLink:permissionMode:sameAccount:read:log:)`` once the tab exists.
    @MainActor public static func finish(_ earlyStart: EarlyStart?, prewarm: CloudAgentPrewarm?, cwd: String?, trusted: Bool, surface: UInt64,
                                         endpoint: @escaping AgentSessionAttachClient.EndpointProvider, ownerLink: @escaping AgentSessionAttachClient.OwnerLink,
                                         permissionMode: String?, sameAccount: @escaping @MainActor @Sendable () -> Bool = { true },
                                         read: @escaping @MainActor @Sendable () async throws -> CloudAgentPrewarm.Credential?,
                                         log: @escaping @Sendable (String) -> Void) async {
        if let earlyStart, let task = earlyStart.prewarmTask {
            if !trusted {
                // No folder trust to wait on: detach so hand-off isn't delayed, and still fall back to a surface prewarm if the early hint wasn't accepted.
                earlyStart.detach()
                guard let prewarm else { return }
                // task-owner: detached background watcher for one best-effort fallback prewarm; ends as soon as the early task settles
                Task { @MainActor in
                    let answer = await task.value
                    guard !answer.accepted, sameAccount() else { return }
                    let began = ContinuousClock.now
                    prewarm.begin(surface: surface, endpoint: endpoint, ownerLink: ownerLink, permissionMode: permissionMode, credentials: read) {
                        log("\($0) in \(CloudStartSteps.milliseconds(began.duration(to: .now))) ms")
                    }
                }
                return
            }
            let answer = await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
            if answer.trusted { return }
            await AgentSessionAttachClient.trustCopiedFolder(cwd, sourceTrusted: trusted, surface: surface, ownerLink: ownerLink, endpoint: endpoint)
            guard !answer.accepted, let prewarm else { return }
            let began = ContinuousClock.now
            prewarm.begin(surface: surface, endpoint: endpoint, ownerLink: ownerLink, permissionMode: permissionMode, credentials: read) {
                log("\($0) in \(CloudStartSteps.milliseconds(began.duration(to: .now))) ms")
            }
            return
        }
        await trustAndPrewarm(prewarm, early: earlyStart?.credential, cwd: cwd, trusted: trusted, surface: surface, endpoint: endpoint, ownerLink: ownerLink,
                              permissionMode: permissionMode, sameAccount: sameAccount, read: read, log: log)
    }

    /// The credential read begun now for any start that will send a prewarm (trusted copy, repo, or home chat),
    /// overlapping the local credential read with workspace and tab creation; nil without a prewarm.
    /// Combined trust-on-prewarm eligibility (`applies(...)`) is recorded separately on `EarlyCredential.canTrustCopy`.
    @MainActor public static func early(_ prewarm: CloudAgentPrewarm?, trusted: Bool, supports: (String) -> Bool, read: @escaping @MainActor @Sendable () async throws -> CloudAgentPrewarm.Credential?) -> EarlyCredential? {
        guard prewarm != nil else { return nil }
        let canTrust = applies(trusted: trusted, cwd: prewarm?.cwd, prewarm: true, supports: supports)
        return EarlyCredential(canTrustCopy: canTrust, read: read)
    }

    /// The copied folder's trust and the chat's agent prewarm, once its tab exists: as one call when `early` already read the
    /// credential (with `sameAccount` still holding) and the daemon records the trust on the prewarm; else the trust (awaited),
    /// then the prewarm begun with nothing waiting for it (cmux#45953), awaiting any in-flight `early` read once instead of
    /// reading again. `log` gets each prewarm's outcome, never a value sent.
    @MainActor public static func trustAndPrewarm(_ prewarm: CloudAgentPrewarm?, early: EarlyCredential?, cwd: String?, trusted: Bool, surface: UInt64,
                                                  endpoint: @escaping AgentSessionAttachClient.EndpointProvider, ownerLink: @escaping AgentSessionAttachClient.OwnerLink,
                                                  permissionMode: String?, sameAccount: @escaping @MainActor @Sendable () -> Bool = { true },
                                                  read: @escaping @MainActor @Sendable () async throws -> CloudAgentPrewarm.Credential?,
                                                  log: @escaping @Sendable (String) -> Void) async {
        if trusted, sameAccount(), let prewarm, let early, early.canTrustCopy, case .success(let credential) = early.result {
            let began = ContinuousClock.now
            let answer = await prewarm.sendTrustingCopy(sourceTrusted: trusted, surface: surface, endpoint: endpoint, ownerLink: ownerLink, permissionMode: permissionMode, credentials: credential)
            log("\(answer.outcome) in \(CloudStartSteps.milliseconds(began.duration(to: .now))) ms, one call")
            if answer.trusted { return }
        }
        await AgentSessionAttachClient.trustCopiedFolder(cwd, sourceTrusted: trusted, surface: surface, ownerLink: ownerLink, endpoint: endpoint)
        guard let prewarm else { return }
        // Hand an in-flight early read to the background prewarm so `openUploaded`'s defer never cancels what it awaits.
        early?.detach()
        let began = ContinuousClock.now
        // Single-flight: await the early read begun beside the open (same pick, same machine) rather than starting a second read.
        prewarm.begin(surface: surface, endpoint: endpoint, ownerLink: ownerLink, permissionMode: permissionMode, credentials: { [early] in
            guard sameAccount() else { throw CancellationError() }
            if let early {
                do {
                    let credential = try await early.value()
                    guard sameAccount() else { throw CancellationError() }
                    return credential
                } catch is CancellationError {
                    guard sameAccount() else { throw CancellationError() }
                } catch {
                    // Early read failed (e.g., before tab key moved); fall through to a fresh read.
                    cloudTrustBesideLogger.debug("early credential read failed; falling back to fresh read: \(String(describing: type(of: error)), privacy: .public)")
                }
            }
            guard sameAccount() else { throw CancellationError() }
            return try await read()
        }) { log("\($0) in \(CloudStartSteps.milliseconds(began.duration(to: .now))) ms") }
    }

    /// The prewarm's launch credential, read from the moment it is made; ``result`` is nil until the read ends. The start
    /// takes ``result`` immediately when it has ended by the time the tab exists, or awaits ``value()`` single-flight on fallback.
    @MainActor
    public final class EarlyCredential {
        public let canTrustCopy: Bool
        public private(set) var result: Result<CloudAgentPrewarm.Credential?, any Error>?
        private var task: Task<Result<CloudAgentPrewarm.Credential?, any Error>, Never>?
        private var detached = false

        public init(canTrustCopy: Bool = true, read: @escaping @MainActor @Sendable () async throws -> CloudAgentPrewarm.Credential?) {
            self.canTrustCopy = canTrustCopy
            // task-owner: the start that made it; cancelled when the start's open returns unless handed to `prewarm.begin` via `detach()`
            task = Task { @MainActor [weak self] in
                let result: Result<CloudAgentPrewarm.Credential?, any Error>
                do { result = .success(try await read()) } catch { result = .failure(error) }
                guard !Task.isCancelled else { return .failure(CancellationError()) }
                self?.result = result
                return result
            }
        }

        /// Awaits the single in-flight read (or returns the completed result immediately).
        public func value() async throws -> CloudAgentPrewarm.Credential? {
            if let result { return try result.get() }
            guard let task else { throw CancellationError() }
            return try await task.value.get()
        }

        /// Transfers lifetime to the background prewarm fallback so the start's defer does not cancel an in-flight read.
        func detach() { detached = true }

        public func cancel() { if !detached { task?.cancel() } }
    }
}
