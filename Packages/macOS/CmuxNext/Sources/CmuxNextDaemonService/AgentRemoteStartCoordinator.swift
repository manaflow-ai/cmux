public import CmuxNextAgentPane
public import CmuxNextDaemon

/// Coordinates the keyed remote start handshake shared by tab hosts.
public nonisolated struct AgentRemoteStartCoordinator: Sendable {
    private let approvals: AgentPaneRemoteApprovals?
    private let servesKeyedReason: Bool
    private let updateMachine: (@Sendable () async -> Bool)?
    /// False (a Cloud machine): a refused keyed start goes unkeyed at once, with no 15 s keyed restart in the start step.
    private let restartsInStart: Bool

    public init(approvals: AgentPaneRemoteApprovals?, servesKeyedReason: Bool,
                updateMachine: (@Sendable () async -> Bool)? = nil, restartsInStart: Bool = true) {
        self.restartsInStart = restartsInStart
        self.approvals = approvals
        self.servesKeyedReason = servesKeyedReason
        self.updateMachine = updateMachine
    }

    public func keyedStart<Started: Sendable>(
        _ cwd: String?, _ harness: String?, _ model: String?,
        proceed: @escaping @Sendable () async throws -> Void,
        start unchecked: @escaping @Sendable (String?, String?, String?, AgentSessionAttachClient.PersonKey?) async throws -> Started
    ) async throws -> Started {
        let start = { @Sendable (cwd: String?, harness: String?, model: String?, key: AgentSessionAttachClient.PersonKey?) in
            try await proceed()
            do { return try await unchecked(cwd, harness, model, key) }
            catch let refusal as AgentRemoteStartRefusal where AgentRemoteStartRefusal.olderDaemonCodes.contains(refusal.code) {
                guard let updateMachine, await updateMachine() else { throw refusal }
                try await proceed()
                return try await unchecked(cwd, harness, model, key)
            }
        }
        guard let approvals, let prepare = approvals.prepare else { return try await start(cwd, harness, model, nil) }
        guard servesKeyedReason else {
            try await proceed(); _ = await prepare(.checkStatus)
            return try await start(cwd, harness, model, nil)
        }
        let key = AgentSessionAttachClient.PersonKey(instance: AcpmuxRemotePersonKeys.shared.instance(machine: approvals.machineID))
        // A keyed start with no held run is always refused (the daemon's `keyed_by` needs a `person_instance`), and a Cloud
        // start answers that refusal by starting unkeyed: go unkeyed at once, saving a whole refused try (its folder read,
        // credential read, start dial and round trip) on every Cloud chat this app holds no key for.
        guard restartsInStart || key.instance != nil else { return try await start(cwd, harness, model, nil) }
        do { return try await start(cwd, harness, model, key) }
        catch let refusal as AgentRemoteStartRefusal where refusal.code == AgentSessionAttachError.needsKeyedStart {
            let current = AcpmuxRemotePersonKeys.shared.instance(machine: approvals.machineID)
            if restartsInStart, current == nil || current == key.instance {
                try await proceed(); _ = await prepare(refusal.keyedRestartSafe == true ? .daemonSaidSafe : .agentsRunning)
            }
            // The run this app has keyed since (the restart above, or another chat's): the chat starts under that key, so the
            // first chat on a machine gets the person's own permission mode too. Refused again, or no new key: unkeyed.
            if let bound = AcpmuxRemotePersonKeys.shared.instance(machine: approvals.machineID), bound != key.instance {
                do { return try await start(cwd, harness, model, .init(instance: bound)) }
                catch let refusal as AgentRemoteStartRefusal where refusal.code == AgentSessionAttachError.needsKeyedStart {}
            }
            return try await start(cwd, harness, model, nil)
        }
    }
}
