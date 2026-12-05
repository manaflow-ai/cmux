public import CmuxNextDaemon
import CmuxNextWakeups
public import Foundation

/// Keeps live Cloud agents on fresh subscription access tokens while this app runs. Once half the
/// life of the token an agent runs on is spent (and at the latest ``lead`` before it expires), it reads
/// the connection's credential again (this Mac's acpmux refreshes a machine's token at half its
/// lifetime) and pushes the new token to every machine session with a live agent on that
/// connection (`agent-session-credentials` -> the machine acpmux's `agent/credentials.update`, which
/// restarts the agent on it and resumes its thread). One read per connection serves
/// all of its agents. A read or push that fails is tried again after ``retry``; an agent whose chat
/// is gone is dropped. A refused sign-in stops the timer and notifies the chat. So a machine always holds
/// a token with at least half its life left: a Cloud chat keeps running that long with this Mac off.
///
/// Each connection's deadline is a ``DemandTimer`` on the injected clock; the wall-clock expiry is
/// read through `now`.
@MainActor
public final class CloudAgentCredentialRefresher {
    /// What one push to one machine session did.
    public enum PushOutcome: Sendable, Equatable {
        case delivered
        /// A failure that may pass (a link down): tried again after ``retry``.
        case failed
        /// The chat is gone from that machine: no more pushes for it.
        case gone
    }

    /// Sends one agent's new credential env to its machine session.
    public typealias Push = @Sendable (_ env: [String: String]) async -> PushOutcome
    /// Replaces an agent's whole credential, including its endpoint, or withdraws it.
    public typealias Replace = @Sendable (_ credential: CloudAgentCredential?) async -> PushOutcome
    /// Reads a connection's credential now.
    public typealias Read = @MainActor (_ connectionID: String) async throws -> CloudAgentCredential

    /// How long before an agent's token expires a fresh one is pushed.
    public nonisolated static let lead: Duration = .seconds(600)
    /// How long after a failed read or push it is tried again.
    public nonisolated static let retry: Duration = .seconds(60)
    /// How long past its token's expiry an agent no push reached is still tried (a Mac that slept,
    /// a machine that was down); then it is dropped, as its chat no longer runs on that token.
    public nonisolated static let giveUp: Duration = .seconds(86_400)

    private struct Agent {
        let instance: String?
        let push: Push
        let replace: Replace?
        let onReauth: @MainActor () -> Void
        /// The expiry of the token its machine has now.
        var delivered: Date
        /// When that token reached its machine.
        var since: Date

        /// When a fresh token is read for it: half the life it was delivered with spent, and at
        /// the latest ``lead`` before it expires.
        var due: Date {
            delivered.addingTimeInterval(-max(Double(CloudAgentCredentialRefresher.lead.components.seconds),
                                              delivered.timeIntervalSince(since) / 2))
        }
    }

    private let read: Read
    private let clock: any Clock<Duration>
    private let now: @Sendable () -> Date
    private var agents: [String: [UUID: Agent]] = [:]
    private var timers: [String: DemandTimer] = [:]
    /// Connections whose refresh runs now: a track then waits for its end to reschedule.
    private var refreshing: Set<String> = []

    public init(clock: any Clock<Duration> = ContinuousClock(), now: @escaping @Sendable () -> Date = { Date() }, read: @escaping Read) {
        (self.clock, self.now, self.read) = (clock, now, read)
    }

    /// Tracks an agent that started on `credential`; nil (not tracked) for one that does not expire.
    @discardableResult
    public func track(_ credential: CloudAgentCredential, onReauth: @escaping @MainActor () -> Void = {},
                      replace: Replace? = nil, push: @escaping Push) -> UUID? {
        guard credential.refreshes, let expires = credential.expiresAt else { return nil }
        let id = UUID()
        agents[credential.connectionID, default: [:]][id] = Agent(instance: credential.instance, push: push, replace: replace, onReauth: onReauth, delivered: expires, since: now())
        if !refreshing.contains(credential.connectionID) { schedule(credential.connectionID, after: nil) }
        return id
    }

    /// Stops refreshing agent `id` (its chat closed or moved).
    public func untrack(_ id: UUID) {
        for (connection, group) in agents where group[id] != nil {
            agents[connection]?[id] = nil
            if agents[connection]?.isEmpty == true { stop(connection) }
        }
    }

    /// How many agents are tracked now.
    public var trackedCount: Int { agents.values.reduce(0) { $0 + $1.count } }

    private func stop(_ connection: String) {
        agents[connection] = nil
        timers.removeValue(forKey: connection)?.cancel()
    }

    /// The next refresh of `connection`: when its soonest agent is ``Agent/due``, or `after` from now
    /// when that is later (a retry).
    private func schedule(_ connection: String, after floor: Duration?) {
        guard let group = agents[connection], let soonest = group.values.map(\.due).min() else {
            return stop(connection)
        }
        let due = soonest.timeIntervalSince(now())
        let wait = max(.seconds(max(due, 0)), floor ?? .zero)
        let timer = timers[connection] ?? DemandTimer(owner: "cloud.agentCredentials.refresh", clock: clock)
        timers[connection] = timer
        timer.schedule(after: wait) { @MainActor [weak self] in await self?.refresh(connection) }
    }

    /// One refresh pass of `connection` (its timer's; internal for tests).
    func refresh(_ connection: String) async {
        refreshing.insert(connection)
        defer { refreshing.remove(connection) }
        let stale = now().addingTimeInterval(-Double(Self.giveUp.components.seconds))
        agents[connection] = agents[connection]?.filter { $0.value.delivered > stale }
        let cutoff = now()
        let due = (agents[connection] ?? [:]).filter { $0.value.due <= cutoff }
        if agents[connection]?.isEmpty ?? true { return stop(connection) }
        guard !due.isEmpty else { return schedule(connection, after: nil) }
        let fresh: CloudAgentCredential
        do {
            fresh = try await read(connection)
        } catch let failure as CloudAgentCredentials.Failure where failure.requiresSignIn {
            let affected = Array((agents[connection] ?? [:]).values)
            stop(connection)
            for agent in affected { agent.onReauth() }
            return
        } catch {
            return schedule(connection, after: Self.retry)
        }
        var retry = false
        for (id, agent) in due {
            guard agents[connection]?[id] != nil else { continue }
            guard fresh.instance == agent.instance else {
                agents[connection]?[id] = nil
                continue
            }
            guard let expires = fresh.expiresAt, expires > agent.delivered else {
                // This Mac's acpmux gave no newer token yet: wait for the last ``lead``, then try
                // every ``retry``.
                agents[connection]?[id]?.since = agent.delivered
                if agent.delivered.timeIntervalSince(cutoff) <= Double(Self.lead.components.seconds) { retry = true }
                continue
            }
            let outcome: PushOutcome
            if let replace = agent.replace { outcome = await replace(fresh) }
            else { outcome = await agent.push(fresh.env) }
            switch outcome {
            case .delivered:
                agents[connection]?[id]?.delivered = expires
                agents[connection]?[id]?.since = cutoff
            case .failed: retry = true
            case .gone: agents[connection]?[id] = nil
            }
        }
        if agents[connection]?.isEmpty ?? true { return stop(connection) }
        schedule(connection, after: retry ? Self.retry : nil)
    }
}

extension CloudAgentCredentialRefresher {
    /// Replaces a live Cloud chat's credential via the owner's link.
    public static func machineReplace(surface: UInt64, sessionID: String, ownerLink: AgentSessionAttachClient.OwnerLink?,
                                      reconnect: AgentSessionAttachClient.Reconnect?,
                                      endpoint: @escaping AgentSessionAttachClient.EndpointProvider) -> Replace {
        { credential in
            let client = AgentSessionAttachClient(surface: surface, reconnect: reconnect, endpoint: endpoint)
            let outcome: PushOutcome
            do {
                _ = try await client.updateCredentials(credential?.env ?? [:], sessionID: sessionID, ownerLink: ownerLink, launchEndpoint: credential?.endpoint)
                outcome = .delivered
            } catch let error as AgentSessionAttachError where error.code == "agent_session.unknown_tab" {
                outcome = .gone
            } catch {
                // A guest that cannot take the write can still be running on the last credential.
                outcome = .failed
            }
            await client.close()
            return outcome
        }
    }

    /// The push to the chat on tab `surface` of a Cloud machine's daemon: `agent-session-credentials`
    /// over the owner answer of its link (``AgentSessionAttachClient/updateCredentials(_:sessionID:ownerLink:launchEndpoint:)``).
    /// A tab its machine no longer has (closed, or a daemon that takes no credential) is gone.
    public static func machinePush(surface: UInt64, sessionID: String, ownerLink: AgentSessionAttachClient.OwnerLink?,
                                   reconnect: AgentSessionAttachClient.Reconnect?,
                                   endpoint: @escaping AgentSessionAttachClient.EndpointProvider) -> Push {
        { env in
            let client = AgentSessionAttachClient(surface: surface, reconnect: reconnect, endpoint: endpoint)
            let outcome: PushOutcome
            do {
                _ = try await client.updateCredentials(env, sessionID: sessionID, ownerLink: ownerLink)
                outcome = .delivered
            } catch let error as AgentSessionAttachError
                        where error.code == "agent_session.unknown_tab" || error.code == AgentSessionAttachClient.startUnsupported {
                outcome = .gone
            } catch {
                outcome = .failed
            }
            await client.close()
            return outcome
        }
    }
}
