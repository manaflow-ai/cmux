public import CmuxNextDaemon
public import Foundation
import CmuxNextCompat
import CryptoKit
import CmuxNextWakeups
import os

/// One model connection's credential as this Mac's acpmux gives it for a Cloud chat
/// (`_acpmux/connections/credential {id}` -> `{family, kind, env, expires_at}`,
/// cmux-tui/docs/model-connections.md "Revision 2"): the variables the machine's agent launches
/// with, straight to the provider. Its descriptions and mirror name the variables, never a value.
public struct CloudAgentCredential: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// The kind whose access token expires and is refreshed while the app runs.
    public static let chatGPTPlan = "chatgpt-plan"

    public let connectionID: String
    let instance: String?
    /// `claude` or `codex`.
    public let family: String
    /// The connection kind, such as `api-key` or `chatgpt-plan`.
    public let kind: String
    public let env: [String: String]
    public let expiresAt: Date?
    public let harness: String?
    public let model: String?
    public let endpoint: AgentSessionAttachClient.LaunchEndpoint?

    public init(connectionID: String, family: String, kind: String, env: [String: String], expiresAt: Date?,
                harness: String? = nil, model: String? = nil, endpoint: AgentSessionAttachClient.LaunchEndpoint? = nil, instance: String? = nil) {
        (self.connectionID, self.family, self.kind, self.env, self.expiresAt) = (connectionID, family, kind, env, expiresAt)
        (self.harness, self.model, self.endpoint) = (harness, model, endpoint)
        self.instance = instance
    }

    /// The reply of `_acpmux/connections/credential` for `connectionID`; nil for any other shape.
    public init?(connectionID: String, reply: Data) {
        guard let object = (try? JSONSerialization.jsonObject(with: reply)) as? [String: Any],
              let family = object["family"] as? String, let kind = object["kind"] as? String,
              let env = object["env"] as? [String: String], !env.isEmpty else { return nil }
        let instance = object["credential_instance"] as? String
        let expires = (object["expires_at"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
        if let metadata = object["endpoint"] {
            guard kind == "endpoint", let harness = object["harness"] as? String,
                  let model = object["model"] as? String,
                  let data = try? JSONSerialization.data(withJSONObject: metadata, options: [.fragmentsAllowed]),
                  let endpoint = try? JSONDecoder().decode(AgentSessionAttachClient.LaunchEndpoint.self, from: data),
                  !endpoint.models.isEmpty else { return nil }
            switch endpoint.kind {
            case .anthropic:
                guard harness == "claude", Set(env.keys) == ["ANTHROPIC_AUTH_TOKEN"] else { return nil }
            case .openAI:
                guard harness == "opencode", Set(env.keys) == ["CMUX_BYO_API_KEY"] else { return nil }
            }
            self.init(connectionID: connectionID, family: family, kind: kind, env: env, expiresAt: expires,
                      harness: harness, model: model, endpoint: endpoint, instance: instance)
        } else {
            guard kind != "endpoint" else { return nil }
            self.init(connectionID: connectionID, family: family, kind: kind, env: env, expiresAt: expires, instance: instance)
        }
    }

    /// A ChatGPT plan token the Mac pushes again before it expires.
    public var refreshes: Bool { (kind == Self.chatGPTPlan || kind == "grok-plan" || kind == "endpoint") && expiresAt != nil }

    public var description: String { "CloudAgentCredential(\(connectionID), \(kind), \(env.keys.sorted().joined(separator: ",")))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror {
        Mirror(self, children: ["connectionID": connectionID, "kind": kind, "names": env.keys.sorted()], displayStyle: .struct)
    }
}

/// The owner's model credentials for Cloud chats (model-connections.md "Revision 2", lane F): the one
/// entry point that reads a connection's credential from this Mac's acpmux, the connection each new
/// Cloud chat starts on (the Cloud start picks it, ``use(choice:chat:machine:harness:claudeAuth:)``), and the
/// ``refresher`` that keeps each live ChatGPT plan agent's token fresh on its machine.
///
/// Nothing here writes a credential anywhere: it is read when a start or a refresh needs it, sent
/// over the machine session, and dropped.
@MainActor
public final class CloudAgentCredentials {
    // `Failure` (and the source code a `.unavailable` names) is in CloudAgentCredentials+Failure.swift.

    /// One `_acpmux/connections/credential {id}` on this Mac's acpmux, as the person: its result.
    public typealias Read = @MainActor (_ connectionID: String) async throws -> Data

    /// Set by the app once it has an acpmux; nil reads nothing.
    public var read: Read?
    private let machineIdentity: String?
    public var readForModel: (@MainActor (String, String) async throws -> Data)?
    /// The connection each new Cloud chat starts on, by machine and chat tab key.
    private var chosen: [ChatKey: Selection] = [:]
    private var tracked: [ChatKey: UUID] = [:]

    private struct Selection {
        let connection: CloudSetup.Choice?
        let harness: String?
        let claudeAuth: AgentSessionAttachClient.ClaudeAuth?
    }

    private struct ChatKey: Hashable { let machine: String, chat: String }

    private struct KeyDelivery: Sendable {
        var id = UUID()
        let binding: String
        let sessionID: String?
        let harness: String
        let model: String?
        let replace: CloudAgentCredentialRefresher.Replace
        let onDelivered: @MainActor () -> Void
        let onRefusal: @MainActor (Failure) -> Void
        // Reconciliation and scheduled refresh share this write queue.
        var write: Task<CloudAgentCredentialRefresher.PushOutcome, Never>?
        var withdrawalPending = false
    }

    package struct ConnectionState: Sendable {
        package let connections: [CloudSetup.Connection]
        fileprivate let disconnected: [String: [String]]

        package init(connections: [CloudSetup.Connection], disconnected: [String: [String]] = [:]) {
            self.connections = connections
            self.disconnected = disconnected
        }
    }

    /// Reads saved connections and explicit disconnects. Nil means the list is unavailable.
    package var readCredentialConnections: (@MainActor () async -> ConnectionState?)?
    /// Reconciles withdrawn bindings on connected guests, including chats without a pane.
    package var withdrawGuestBindings: (@MainActor ([String]) async -> Bool)?

    /// Finds a candidate for withdrawal. The RPC rechecks the owner answer on its own connection.
    package static func withdrawalOwnerLink(for machine: CloudMachine, user: String,
                                            appLink: CloudLinkSession) -> AgentSessionAttachClient.OwnerLink? {
        guard appLink.ownership.callerOwnsVM, CloudTransferRules.isOwner(machine, user: user) else { return nil }
        return CloudMachineLinks(appLink: appLink).ownerLink
    }
    private var guestWithdrawalPending = false

    /// Subscribes to local connection changes while guest reconciliation is active.
    /// Yields when the daemon acknowledges the watch and after subsequent changes.
    public var watchCredentialConnections: (@MainActor () async -> AsyncStream<Void>?)?
    private var keyWatch: Task<Void, Never>?
    private let keyWatchRetry: DemandTimer
    private var keyWatchRetryDelay: Duration = .seconds(2)
    private var keyDeliveries: [ChatKey: KeyDelivery] = [:]
    private(set) var keySync: Task<Void, Never>?
    private var keyChangesPending = false
    private var keyReadPending = false
    private let withdrawalRetry: DemandTimer

    /// Reconcile an owner's bound launches after a connection change or a guest reconnect.
    public func credentialConnectionsChanged() {
        guard needsKeyWatch else { return }
        startKeyWatch()
        queueKeySync()
    }

    private var needsKeyWatch: Bool { withdrawGuestBindings != nil || !keyDeliveries.isEmpty }

    private func startKeyWatch() {
        guard needsKeyWatch, keyWatch == nil, let watchCredentialConnections else { return }
        keyWatchRetry.cancel()
        // task-owner: keyWatch, until acpmux closes its watch or reconciliation is no longer needed.
        keyWatch = Task { [weak self] in
            if let changes = await watchCredentialConnections(), !Task.isCancelled {
                for await _ in changes {
                    guard let self, !Task.isCancelled else { break }
                    self.keyWatchRetryDelay = .seconds(2)
                    self.queueKeySync()
                }
            }
            self?.keyWatchEnded()
        }
    }

    private func keyWatchEnded() {
        keyWatch = nil
        guard needsKeyWatch else { return }
        let delay = keyWatchRetryDelay
        keyWatchRetryDelay = min(delay * 2, CloudAgentCredentialRefresher.retry)
        keyWatchRetry.scheduleIfIdle(after: delay) { @MainActor [weak self] in
            self?.startKeyWatch()
        }
    }

    private func stopKeyWatchIfIdle() {
        guard !needsKeyWatch else { return }
        keyWatch?.cancel()
        keyWatchRetry.cancel()
        keyWatchRetryDelay = .seconds(2)
        keyReadPending = false
        withdrawalRetry.cancel()
    }

    private func queueKeySync() {
        keyChangesPending = true
        guard keySync == nil else { return }
        // task-owner: keySync; changes coalesce into this worker and send in order.
        keySync = Task { [weak self] in await self?.syncKeys() }
    }

    private func syncKeys() async {
        defer {
            keySync = nil
            stopKeyWatchIfIdle()
            if needsKeyWatch && (keyReadPending || guestWithdrawalPending || keyDeliveries.values.contains(where: \.withdrawalPending)) {
                withdrawalRetry.scheduleIfIdle(after: CloudAgentCredentialRefresher.retry) { @MainActor [weak self] in
                    self?.queueKeySync()
                }
            } else {
                withdrawalRetry.cancel()
            }
        }
        while keyChangesPending {
            keyChangesPending = false
            guard let readCredentialConnections else { continue }
            guard let state = await readCredentialConnections() else {
                keyReadPending = true
                continue
            }
            keyReadPending = false
            for (chat, delivery) in keyDeliveries {
                await reconcile(chat, delivery: delivery, state: state)
            }
            if let withdrawGuestBindings, !keyChangesPending {
                let bindings = withdrawnBindings(in: state)
                if bindings.isEmpty {
                    guestWithdrawalPending = false
                } else {
                    guestWithdrawalPending = await !withdrawGuestBindings(bindings)
                }
            }
        }
    }

    private func withdrawnBindings(in state: ConnectionState) -> [String] {
        var withdrawn = Set<String>(state.connections.compactMap { connection in
            guard connection.canServeCloud, !connection.servesCloud else { return nil }
            return binding(connection: connection.id, instance: connection.credentialInstance)
        })
        for (id, instances) in state.disconnected {
            withdrawn.formUnion(instances.compactMap { binding(connection: id, instance: $0) })
        }
        return withdrawn.sorted()
    }

    /// Whether it delivered the connection's credential now.
    @discardableResult
    private func reconcile(_ chat: ChatKey, delivery: KeyDelivery, state: ConnectionState) async -> Bool {
        guard keyDeliveries[chat]?.id == delivery.id, let separator = delivery.binding.firstIndex(of: ":") else { return false }
        let id = String(delivery.binding[..<separator])
        let connection = state.connections.first { binding(connection: $0.id, instance: $0.credentialInstance) == delivery.binding }
        let disconnected = state.disconnected[id]?.contains { binding(connection: id, instance: $0) == delivery.binding } == true
        if disconnected || connection.map({ $0.canServeCloud && !$0.servesCloud }) == true {
            stopRefresh(chat)
            let outcome = await send(nil, to: chat, delivery: delivery)
            guard keyDeliveries[chat]?.id == delivery.id else { return false }
            keyDeliveries[chat]?.withdrawalPending = outcome == .failed
            if outcome == .delivered && disconnected { keyDeliveries[chat] = nil }
            // Keep an opted-out connection tracked so the same open chat resumes on re-enable.
            return false
        }
        guard let connection, connection.servesCloud else { return false }
        keyDeliveries[chat]?.withdrawalPending = false
        guard connection.enabled, connection.signedIn else { return false }
        do {
            // A Cloud machine back from a pause (a new link) or a pane reattached reads the credential again from this
            // Mac's acpmux, which may not answer for a moment: read again within the bound, as a start does (cmux#64262).
            guard let credential = try await Self.retryingUnavailable({
                try await self.boundCredential(delivery.binding, model: delivery.model, harness: delivery.harness)
            }) else { return false }
            guard await send(credential, to: chat, delivery: delivery) == .delivered,
                  keyDeliveries[chat]?.id == delivery.id else { return false }
            trackRefresh(credential, chat: chat, delivery: delivery)
            delivery.onDelivered()
            return true
        } catch Failure.unavailable(_, _) {
            // Still unread: no notice ("temporarily unavailable" over an idle chat's composer was a dead end, cmux#66354).
            // The next key sync reads it again (a minute later, or on the next connection change or link).
            if keyDeliveries[chat]?.id == delivery.id { keyReadPending = true }
        } catch let failure as Failure {
            if keyDeliveries[chat]?.id == delivery.id { delivery.onRefusal(failure) }
        } catch {}
        return false
    }

    private func send(_ credential: CloudAgentCredential?, to chat: ChatKey, delivery: KeyDelivery) async
        -> CloudAgentCredentialRefresher.PushOutcome {
        guard let current = keyDeliveries[chat], current.id == delivery.id else { return .gone }
        // task-owner: the delivery retains its most recent write so the next write follows it.
        let write = Task { [weak self] in
            _ = await current.write?.value
            guard let next = self?.keyDeliveries[chat], next.id == delivery.id else {
                return CloudAgentCredentialRefresher.PushOutcome.gone
            }
            return await next.replace(credential)
        }
        keyDeliveries[chat]?.write = write
        let result = await write.value
        if result == .gone, keyDeliveries[chat]?.id == delivery.id {
            keyDeliveries[chat] = nil
            stopRefresh(chat)
            stopKeyWatchIfIdle()
        }
        return result
    }

    private func stopRefresh(_ chat: ChatKey) {
        if let previous = tracked.removeValue(forKey: chat) { refresher.untrack(previous) }
    }

    @discardableResult
    private func trackRefresh(_ credential: CloudAgentCredential, chat: ChatKey, delivery: KeyDelivery) -> UUID? {
        stopRefresh(chat)
        let id = refresher.track(credential, onReauth: {
            delivery.onRefusal(.refused(reason: "chatgpt.reauth_required"))
        }, replace: { [weak self] credential in
            guard let self, let credential else { return .gone }
            return await self.refresh(credential, chat: chat, delivery: delivery)
        }, push: { _ in .gone })
        tracked[chat] = id
        return id
    }

    private func refresh(_ credential: CloudAgentCredential, chat: ChatKey, delivery: KeyDelivery) async
        -> CloudAgentCredentialRefresher.PushOutcome {
        guard tracked[chat] != nil else { return .gone }
        return await send(credential, to: chat, delivery: delivery)
    }

    /// Reattach through the same reconciliation as Settings, including a refused withdrawal.
    package func restoreBinding(_ binding: String, chat: String, machine: String, sessionID: String, harness: String, model: String?,
                                replace: @escaping CloudAgentCredentialRefresher.Replace,
                                onDelivered: @escaping @MainActor () -> Void,
                                onRefusal: @escaping @MainActor (Failure) -> Void) async {
        let key = ChatKey(machine: machine, chat: chat)
        let previous = keyDeliveries[key]
        let sameBinding = previous?.binding == binding && previous?.sessionID == sessionID
        if !sameBinding { stopRefresh(key) }
        keyDeliveries[key] = KeyDelivery(id: (sameBinding ? previous?.id : nil) ?? UUID(), binding: binding,
                                         sessionID: sessionID, harness: harness, model: model, replace: replace,
                                         onDelivered: onDelivered, onRefusal: onRefusal, write: previous?.write,
                                         withdrawalPending: sameBinding && previous?.withdrawalPending == true)
        credentialConnectionsChanged()
        await keySync?.value
    }

    /// One Cloud machine's live daemon handshake as the app sees it (nil while none is live).
    public struct MachineLink: Sendable, Equatable {
        public let machine: String
        public let handshake: String?
        public init(machine: String, handshake: String?) { (self.machine, self.handshake) = (machine, handshake) }
    }

    /// The last live handshake seen per machine (``linked(machine:handshake:)``).
    private var handshakes: [String: String] = [:]
    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "cloud.credentials")

    /// Follows the app's Cloud machines' handshakes (`links`, read under observation) until the app quits, and
    /// sends each machine's chats their credentials again on every new one (cmux#57418): a VM that paused and
    /// resumed, a daemon an update, crash or rollback restarted. The machine's acpmux keeps a launch
    /// credential only in memory, so one restarted while the chat's agent slept lost it and the next turn ran
    /// signed out ("Not logged in · Please run /login"). A refused daemon (`refused`) is no link.
    @discardableResult
    public func resendOnNewLinks(_ links: @escaping @MainActor @Sendable () -> [MachineLink]) -> Task<Void, Never> {
        // task-owner: app lifetime (AppServices.afterFirstFrame); follows the Cloud machines' handshakes
        Task { [weak self] in
            for await snapshot in ObservationStream(links) {
                guard let self else { return }
                for link in snapshot where self.linked(machine: link.machine, handshake: link.handshake) {
                    let sent = await self.resend(machine: link.machine)
                    Self.logger.info("cloud machine \(link.machine, privacy: .public): new link, sent \(sent) chat credential(s) again")
                }
            }
        }
    }

    /// Machine `machine`'s daemon answered handshake `handshake`: whether it is a new one (the first seen
    /// counts too, as the app cannot know what the machine kept meanwhile) with chats whose credentials are due
    /// again (``resend(machine:)``). Nil or `refused` is no link.
    package func linked(machine: String, handshake: String?) -> Bool {
        guard let handshake, handshake != "refused", handshakes[machine] != handshake else { return false }
        handshakes[machine] = handshake
        return keyDeliveries.keys.contains { $0.machine == machine }
    }

    /// Sends every chat on `machine` its bound connection's credential again, read now, by the same
    /// reconciliation as a connection change (a connection turned off or disconnected is withdrawn, not sent).
    /// How many were delivered; nothing when the connection list cannot be read (the next link tries again).
    @discardableResult
    package func resend(machine: String) async -> Int {
        guard let readCredentialConnections, let state = await readCredentialConnections() else { return 0 }
        var sent = 0
        for (chat, delivery) in keyDeliveries where chat.machine == machine {
            if await reconcile(chat, delivery: delivery, state: state) { sent += 1 }
        }
        // A credential this Mac's acpmux did not give yet is read again by a key sync, as a connection change would.
        if keyReadPending, keySync == nil {
            withdrawalRetry.scheduleIfIdle(after: CloudAgentCredentialRefresher.retry) { @MainActor [weak self] in self?.queueKeySync() }
        }
        return sent
    }

    public private(set) lazy var refresher = CloudAgentCredentialRefresher { [weak self] id in
        guard let self else { throw Failure.unavailable(connection: id, source: Failure.Source.noReader) }
        return try await self.credential(forConnection: id)
    }

    public init(machineIdentity: String? = nil, clock: any Clock<Duration> = ContinuousClock(), read: Read? = nil) {
        self.machineIdentity = machineIdentity
        self.keyWatchRetry = DemandTimer(owner: "cloud.agentCredentials.keyWatchRetry", clock: clock)
        self.withdrawalRetry = DemandTimer(owner: "cloud.agentCredentials.withdrawalRetry", clock: clock)
        self.read = read
    }

    deinit { keyWatch?.cancel() }

    /// The guest stores the route id with a digest scoped to this Mac and this saved connection.
    package func credentialBinding(_ credential: CloudAgentCredential) -> String? {
        binding(connection: credential.connectionID, instance: credential.instance)
    }

    private func binding(connection: String, instance: String?) -> String? {
        guard let machineIdentity, let instance, let uuid = UUID(uuidString: instance) else { return nil }
        let data = Data("cmux.cloud.credential\n\(machineIdentity)\n\(uuid.uuidString)".utf8)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return "\(connection):\(digest)"
    }

    package func boundCredential(_ expected: String, model: String?, harness: String?) async throws -> CloudAgentCredential? {
        guard let separator = expected.firstIndex(of: ":") else { return nil }
        let id = String(expected[..<separator])
        let fresh = try await credential(forConnection: id, model: model, harness: harness)
        return credentialBinding(fresh) == expected ? fresh : nil
    }

    /// The credential of connection `id`, read now for the selected harness and model.
    public func credential(forConnection id: String, model: String? = nil, harness: String? = nil) async throws -> CloudAgentCredential {
        let reply: Data
        if let model = model ?? (harness == "openrouter" ? "openrouter/default" : nil), let readForModel {
            reply = try await readForModel(id, model)
        } else if let read {
            reply = try await read(id)
        } else {
            throw Failure.unavailable(connection: id, source: Failure.Source.noReader)
        }
        guard let credential = CloudAgentCredential(connectionID: id, reply: reply) else {
            throw Failure.unavailable(connection: id, source: Failure.Source.badReply)
        }
        return credential
    }

    /// Records the connection or explicit Claude route for this chat's pending launch.
    public func use(choice: CloudSetup.Choice = .fallback, chat: String, machine: String, harness: String? = nil, claudeAuth: AgentSessionAttachClient.ClaudeAuth? = nil) {
        let key = ChatKey(machine: machine, chat: chat)
        if case .connection = choice {
            chosen[key] = Selection(connection: choice, harness: harness, claudeAuth: nil)
        } else {
            chosen[key] = claudeAuth.map { Selection(connection: nil, harness: harness, claudeAuth: $0) }
        }
    }

    public func stopDeliveringCredential(chat: String, machine: String, harness: String) {
        let key = ChatKey(machine: machine, chat: chat)
        chosen[key] = Selection(connection: nil, harness: harness, claudeAuth: nil)
        keyDeliveries[key] = nil
        stopRefresh(key)
        stopKeyWatchIfIdle()
    }

    /// The chat's tab got the key `key` on `machine` (not the one its start planned): its choice follows.
    public func move(chat: String, to key: String, machine: String) {
        guard let id = chosen.removeValue(forKey: ChatKey(machine: machine, chat: chat)) else { return }
        chosen[ChatKey(machine: machine, chat: key)] = id
    }

    /// The guest authentication source the Cloud start selected for this harness.
    public func claudeAuth(chat: String, machine: String, harness: String?) -> AgentSessionAttachClient.ClaudeAuth? {
        guard CloudSetup.family(of: harness) == "claude",
              let selection = chosen[ChatKey(machine: machine, chat: chat)],
              selection.harness == nil || selection.harness == harness else { return nil }
        return selection.claudeAuth
    }

    /// The connection chosen for `chat` on `machine`, if any.
    package func connectionChoice(chat: String, machine: String) -> CloudSetup.Choice? {
        chosen[ChatKey(machine: machine, chat: chat)]?.connection
    }

    /// Cloud first use's rule, set by the app (``CloudSetup/choose(harness:model:account:)``): the connection a Cloud
    /// chat that no Cloud start chose for launches on (`cmux chat --on vm`, `cmux cloud start-session`, a new chat
    /// opened in a machine's workspace). Nil: such a chat starts on the machine's own route.
    public var setup: CloudSetup?

    /// Opens the recovery form for the machine where this chat's connection failed.
    public func openModelConnectionSettings(machine: String, harness: String?, session: String?) {
        let harness = harness ?? "codex"
        let family = CloudSetup.family(of: harness) ?? harness
        setup?.connect(family: family, machine: machine, recoverySession: family == "claude" ? session : nil)
    }

    /// The credential the chat's start sends, read now. A chosen connection that cannot be read throws:
    /// the start says so instead of using another route. With no choice, the connection Cloud first use
    /// picks for `harness` (``setup``). A selected Gemini or Grok connection must still match its saved instance.
    public func launchCredential(chat: String, machine: String, harness: String? = nil, model: String? = nil) async throws -> CloudAgentCredential? {
        if let selection = chosen[ChatKey(machine: machine, chat: chat)],
           selection.harness == nil || selection.harness == harness,
           selection.claudeAuth == nil || CloudSetup.family(of: harness) == "claude" {
            guard let connection = selection.connection else { return nil }
            return try await launchCredentialOrMachineRoute(for: connection, harness: harness, model: model)
        }
        guard let choice = await setup?.choose(harness: harness, model: model, account: nil),
              let picked = choice.connectionID else { return nil }
        if choice.requiresCredentialInstance {
            // Gemini and Grok have no other Cloud route, so their pick must be read. Any other family
            // picked for the person (a Claude token from Settings > Models) falls back to the machine's
            // own route when the read keeps failing, as a pick with no saved instance does. Since #54956
            // a failed read here refused the whole start (cloud-chat-999, cmuxterm-hq run 46117963202).
            return try await launchCredentialOrMachineRoute(for: choice, harness: harness, model: model)
        }
        let connection = await setup?.launchConnection(picked)
        if connection?.endpointCredentials == true || connection?.kind == CloudAgentCredential.chatGPTPlan {
            // No other route serves an endpoint or ChatGPT plan pick: a read this Mac's acpmux did not answer
            // for a moment (``retryingUnavailable(_:)``) is read again before the start is refused.
            return try await Self.retryingUnavailable { try await self.credentialOrSignInOnMachine(picked, model: model, harness: harness) }
        }
        return try? await credential(forConnection: picked, model: model, harness: harness)
    }

    /// ``credential(forConnection:model:harness:)``, or nil when acpmux answers that the connection signs in
    /// on the machine itself (``Failure/signsInOnMachine``): the start goes with no token, nothing is tracked.
    private func credentialOrSignInOnMachine(_ id: String, model: String?, harness: String?) async throws -> CloudAgentCredential? {
        do {
            return try await credential(forConnection: id, model: model, harness: harness)
        } catch let failure as Failure where failure.signsInOnMachine {
            Self.logger.notice("cloud credential: \(id, privacy: .public) signs in on the machine")
            return nil
        }
    }

    /// The credential for a connection Cloud first use picked (``CloudSetup/launchReadiness(harness:model:account:readyClaude:)``),
    /// whether the start recorded it (``use(choice:chat:machine:harness:claudeAuth:)``: `cmux cloud start-session`,
    /// a chat's first send) or not: and for the prewarm beside such a start. A pick that must match its saved instance
    /// (a Claude token from Settings > Models) is read again within ``unavailableRetries``; when it still cannot be read
    /// the chat starts on the machine's own route, unless its family has no other route (Gemini, Grok: read once, as
    /// before). Since #64262 only a chat no start chose for fell back; every CLI and app start records its pick, so
    /// its read still refused the start: "The connection is temporarily unavailable"
    /// (production probe, 2026-11-28 06Z to 21Z). The read's failure is logged with the connection and its reason.
    ///
    /// A pick with no fallback (Gemini, Grok, a chosen connection with no saved instance) is read within the same bound
    /// before its start is refused: one `.unavailable` read (this Mac's acpmux restarting, its person line not open
    /// yet) refused the start, and the start deleted its new machine (production probe, 2026-11-29 16Z to 20Z:
    /// "started but its agent didn't (The connection is temporarily unavailable)"; goal cloud-errors-self-recover).
    package func launchCredentialOrMachineRoute(for choice: CloudSetup.Choice, harness: String?, model: String?) async throws -> CloudAgentCredential? {
        guard choice.requiresCredentialInstance, !choice.hasNoOtherRoute else {
            return try await Self.retryingUnavailable { try await self.launchCredential(for: choice, harness: harness, model: model) }
        }
        do {
            return try await Self.retryingUnavailable { try await self.launchCredential(for: choice, harness: harness, model: model) }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            Self.logger.notice("cloud credential read failed, starting on the machine's route: \(String(describing: error), privacy: .public) harness=\(harness ?? "-", privacy: .public)")
            return nil
        }
    }


    /// How many more reads a picked connection gets after one answered `.unavailable` (the person line did
    /// not open, the daemon was restarting): 250 then 750 ms apart, about a second in all, then the caller's fallback.
    nonisolated static let unavailableRetries = 2

    /// Runs `read`, again after a backoff each time it throws `.unavailable`, up to ``unavailableRetries`` more
    /// times; a refusal, an instance mismatch (a read again gives the same) or the last failure is thrown as is.
    static func retryingUnavailable<T>(_ read: () async throws -> T) async throws -> T {
        var backoff = Backoff(initial: .milliseconds(250), maximum: .milliseconds(750), multiplier: 3, jitter: 0.2)
        for _ in 0..<unavailableRetries {
            do { return try await read() } catch let failure as Failure where failure.unavailableSource.map({ $0 != Failure.Source.instanceMismatch }) == true {
                // concurrency-allow: Backoff.wait is an async sleep after a failed read, not a blocking wait.
                try await backoff.wait(owner: "cloud-credentials.launch-read")
            }
        }
        return try await read()
    }

    /// Reads the launch credential for a choice already made, including when prewarming the agent.
    package func launchCredential(for choice: CloudSetup.Choice, harness: String?, model: String?) async throws -> CloudAgentCredential? {
        guard case .connection(let id, _, let instance) = choice else { return nil }
        guard let credential = try await credentialOrSignInOnMachine(id, model: model, harness: harness) else { return nil }
        if choice.requiresCredentialInstance {
            guard let expected = instance.flatMap(UUID.init(uuidString:)),
                  credential.instance.flatMap(UUID.init(uuidString:)) == expected else {
                throw Failure.unavailable(connection: id, source: Failure.Source.instanceMismatch)
            }
        }
        return credential
    }

    /// The login a move to `machine` carries (`link agent move --login-stdin`), read now, so the chat resumes there signed in:
    /// only when the Cloud API said the machine is the owner's (`vmKind` `owner`). As ``launchCredential(chat:machine:harness:model:)``,
    /// a chosen connection that cannot be read throws, and the move stays where it is.
    public func moveCredential(vmKind: String, chat: String, machine: String, harness: String?) async throws -> CloudAgentCredential? {
        guard vmKind == "owner",
              let credential = try await launchCredential(chat: chat, machine: machine, harness: harness) else { return nil }
        guard credential.endpoint == nil, credential.env.count == 1, let name = credential.env.keys.first else {
            throw Failure.refused(reason: "connections.move_unsupported")
        }
        // The move carries the connection's binding with a setup token or an API key, so a later opt-out
        // or Disconnect reaches the moved chat. A connection with no binding cannot be withdrawn: refuse.
        switch name {
        case "CMUX_CHATGPT_ACCESS_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN":
            return credential
        case "ANTHROPIC_API_KEY", "OPENAI_API_KEY", "ANTHROPIC_AUTH_TOKEN":
            guard credentialBinding(credential) != nil else { throw Failure.unavailable(connection: credential.connectionID, source: Failure.Source.noBinding) }
            return credential
        default:
            throw Failure.refused(reason: "connections.move_unsupported")
        }
    }

    /// A move that carried `credential` landed on the machine's tab `surface`: as ``started(chat:machine:sessionID:on:onReauth:replace:push:)``, its ChatGPT
    /// plan token kept fresh there as after a Cloud start. No credential: nothing.
    public func moved(chat: String, machine: String, on credential: CloudAgentCredential?, surface: UInt64,
                      ownerLink: AgentSessionAttachClient.OwnerLink?, endpoint: @escaping AgentSessionAttachClient.EndpointProvider) {
        guard let credential else { return }
        let key = ChatKey(machine: machine, chat: chat)
        chosen[key] = nil
        stopRefresh(key)
        let push = CloudAgentCredentialRefresher.machinePush(surface: surface, sessionID: chat, ownerLink: ownerLink, reconnect: nil, endpoint: endpoint)
        tracked[key] = refresher.track(credential, push: push)
    }

    /// The chat started on `credential`: its choice is spent, a ChatGPT plan token is kept fresh
    /// on that machine through `push` (``CloudAgentCredentialRefresher/track(_:push:)``), and every
    /// kind is sent again when this Mac's link to that machine comes back (``linkReturned(machine:)``).
    @discardableResult
    public func started(chat: String, machine: String, sessionID: String? = nil, on credential: CloudAgentCredential,
                        onReauth: @escaping @MainActor () -> Void = {},
                        replace: CloudAgentCredentialRefresher.Replace? = nil,
                        push: @escaping CloudAgentCredentialRefresher.Push) -> UUID? {
        let key = ChatKey(machine: machine, chat: chat)
        chosen[key] = nil
        stopRefresh(key)
        live[machine, default: [:]][chat] = LiveChat(connection: credential.connectionID, push: push)
        guard let binding = credentialBinding(credential) else {
            keyDeliveries[key] = nil
            // A pre-instance Mac daemon still returns valid ChatGPT refresh tokens.
            let id = refresher.track(credential, onReauth: onReauth, replace: replace, push: push)
            tracked[key] = id
            return id
        }
        let delivery = KeyDelivery(binding: binding, sessionID: sessionID, harness: credential.harness ?? credential.family, model: credential.model,
                                   replace: replace ?? { credential in await push(credential?.env ?? [:]) },
                                   onDelivered: {}, onRefusal: { if $0.requiresSignIn { onReauth() } },
                                   write: keyDeliveries[key]?.write)
        keyDeliveries[key] = delivery
        credentialConnectionsChanged()
        return trackRefresh(credential, chat: key, delivery: delivery)
    }

    /// Each live chat this app started on a credential, by machine and chat tab key: the
    /// connection it runs on (an id, never a value) and the push to its machine session.
    private struct LiveChat {
        let connection: String
        let push: CloudAgentCredentialRefresher.Push
    }
    private var live: [String: [String: LiveChat]] = [:]

    /// The trigger: each handshake of `machine`'s daemon connection (`store`, its link back: a resume, a
    /// reconnect, its daemon restarted) runs ``linkReturned(machine:)``.
    public func watchLink(_ store: DaemonStore, machine: String) {
        store.onConnected = { [weak self] in
            // task-owner: one re-send per handshake; it ends after one read per connection and one push per chat.
            Task { await self?.linkReturned(machine: machine) }
        }
    }

    /// How many chats on `machine` get their credential again when its link comes back.
    public func liveCount(machine: String) -> Int { live[machine]?.count ?? 0 }

    /// This Mac's link to `machine` came back (a resume, a reconnect, its daemon restarted): the
    /// machine's acpmux may have restarted and forgotten every credential, which lives only in its
    /// memory (cmux#40159: no login is ever written onto a Cloud machine). Every live chat there
    /// gets its credential again, any provider and kind, read now (one read per connection). A
    /// chat its machine no longer has is dropped; a failed read or push waits for the next return.
    public func linkReturned(machine: String) async {
        guard let chats = live[machine], !chats.isEmpty else { return }
        for (connection, group) in Dictionary(grouping: chats, by: { $0.value.connection }) {
            guard let fresh = try? await credential(forConnection: connection) else { continue }
            for (chat, entry) in group {
                if await entry.push(fresh.env) == .gone { live[machine]?[chat] = nil }
            }
        }
        if live[machine]?.isEmpty == true { live[machine] = nil }
    }
}
