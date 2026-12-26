import CmuxNextActions
public import CmuxNextDaemon

/// Daemon route capture and ledger wiring for `AgentCLIUpdateActions`.
extension AgentCLIUpdateActions {
    public struct Daemons {
        let active: @MainActor () -> (any AgentUpdateDaemonTarget)?, all: @MainActor () -> [any AgentUpdateDaemonTarget], machine: @MainActor (String) -> (any AgentUpdateDaemonTarget)?
        /// Why a daemon that takes no agent update never will (a Cloud machine), in the person's words; nil: an older cmux.
        let never: @MainActor (any AgentUpdateDaemonTarget) -> String?
        public init(active: @escaping @MainActor () -> (any AgentUpdateDaemonTarget)?, all: @escaping @MainActor () -> [any AgentUpdateDaemonTarget], machine: @escaping @MainActor (String) -> (any AgentUpdateDaemonTarget)?,
                    never: @escaping @MainActor (any AgentUpdateDaemonTarget) -> String? = { _ in nil }) {
            (self.active, self.all, self.machine, self.never) = (active, all, machine, never)
        }
    }

    public convenience init(daemons: Daemons, unsupported: @escaping @MainActor () -> String, nothingToUpdate: @escaping @MainActor () -> String, stillUpdating: @escaping @MainActor (String) -> String,
                            personOnlyMessage: @escaping @MainActor () -> String = { "Only you can start this, with a click or key in the page." }, describeError: ((any Error) -> String)? = nil, localMachine: String) {
        let registered: @MainActor (any AgentUpdateDaemonTarget) -> Bool = { daemons.machine($0.machineID) === $0 }
        let ledger: @MainActor () async throws -> (AgentCLIIntentLedger, @MainActor () -> Bool) = {
            guard let local = daemons.machine(localMachine) else { throw DaemonError.notConnected }
            let (connection, machine, session, current) = try Route.connected(local, registered: registered)
            return (try await connection.agentCLIIntentLedger(expectedMachineID: machine, expectedSessionID: session), current)
        }
        self.init(capture: { invocation in
            if let target = invocation.target {
                guard target.kind == .machine, let daemon = daemons.machine(target.id) else { throw DaemonError.notConnected }
                return try Route.capture(daemon, registered: registered, never: daemons.never)
            }
            guard let daemon = daemons.active() else { throw DaemonError.notConnected }
            return try Route.capture(daemon, registered: registered, never: daemons.never)
        }, persistence: .ledger(ledger), captureRecovered: { machine, session in
            guard let original = daemons.all().first(where: { $0.identity?.machineResourceID == machine && $0.identity?.sessionResourceID == session }) else { throw DaemonError.notConnected }
            return try Route.capture(original, registered: registered, never: daemons.never)
        }, unsupported: unsupported, nothingToUpdate: nothingToUpdate, stillUpdating: stillUpdating, personOnlyMessage: personOnlyMessage, describeError: describeError ?? { AgentCLIUpdateActions.text($0) }, localMachine: localMachine)
    }
}

/// The local owner's Rust ledger; each call recaptures it and rechecks the route after.
extension AgentCLIUpdateActions.Persistence {
    static func ledger(_ capture: @escaping @MainActor () async throws -> (AgentCLIIntentLedger, @MainActor () -> Bool)) -> Self {
        func use<T>(_ body: @MainActor (AgentCLIIntentLedger) async throws -> T) async throws -> T {
            let (ledger, current) = try await capture(); guard current() else { throw DaemonError.notConnected }
            let result = try await body(ledger); guard current() else { throw DaemonError.notConnected }; return result
        }
        return Self(record: { inputs in _ = try await use { try await $0.record(inputs) } }, list: { try await use { try await $0.list() } },
                    attach: { input, receipt in _ = try await use { try await $0.attach(key: input.key, receipt: receipt) } }, settle: { keys in try await use { try await $0.settle(keys: keys) } })
    }
}

/// Captures one daemon's connected machine/session owner and connection epoch.
extension AgentCLIUpdateActions.Route {
    static func connected(_ daemon: any AgentUpdateDaemonTarget, registered: @escaping @MainActor (any AgentUpdateDaemonTarget) -> Bool) throws -> (DaemonConnection, ResourceID, ResourceID, @MainActor () -> Bool) {
        guard registered(daemon), !daemon.isPolicyBlocked, case .connected = daemon.store.connectionState, let connection = daemon.connection, let identity = daemon.identity,
              let machine = identity.machineResourceID, let session = identity.sessionResourceID else { throw DaemonError.notConnected }
        let epoch = daemon.store.connectionEpoch
        let current: @MainActor () -> Bool = { [weak daemon] in
            guard let daemon, registered(daemon), !daemon.isPolicyBlocked, case .connected = daemon.store.connectionState else { return false }
            return daemon.connection === connection && daemon.store.connectionEpoch == epoch && daemon.identity?.machineResourceID == machine && daemon.identity?.sessionResourceID == session
        }
        return (connection, machine, session, current)
    }

    private static let updates = "agent-cli-update-job-resolve-v1"

    /// A machine that takes no agent update from the app says why in words that help, not "needs a cmux update".
    static func requireUpdates(_ served: Bool, never: @MainActor () -> String?) throws {
        if served { return }
        if let reason = never() { throw ActionFailure(message: reason) }
        throw DaemonError.missingCapabilities([updates])
    }

    public static func capture(_ daemon: any AgentUpdateDaemonTarget, registered: @escaping @MainActor (any AgentUpdateDaemonTarget) -> Bool,
                               never: @MainActor (any AgentUpdateDaemonTarget) -> String? = { _ in nil }) throws -> Self {
        let (connection, machine, session, current) = try connected(daemon, registered: registered)
        try requireUpdates(daemon.identity?.capabilities.contains(updates) == true, never: { never(daemon) })
        let sideEvents = daemon.store.sideEvents
        guard let stamp = sideEvents.controlStamp, stamp.sourceID == connection.eventSourceID else { throw DaemonError.notConnected }
        var carrier: AgentCLIJobCarrier?
        let captured: @MainActor () async throws -> AgentCLIJobCarrier = {
            guard current() else { throw DaemonError.notConnected }; if let carrier { return carrier }
            let jobs = try await connection.agentCLIJobs(expectedMachineID: machine, expectedSessionID: session)
            guard current() else { throw DaemonError.notConnected }; carrier = jobs; return jobs
        }
        return Self(machine: machine, session: session, isCurrent: current, inventory: { try await captured().inventory() }, start: { cli, key in try await captured().startUpdate(cli: cli, idempotencyKey: key) },
                    observe: { receipt in try await captured().observe(receipt) }, resolve: { cli, key in try await captured().resolveUpdate(cli: cli, idempotencyKey: key) },
                    changes: { AgentCLIUpdateActions.terminalChanges(sideEvents: sideEvents, stamp: stamp, current: current) })
    }
}
