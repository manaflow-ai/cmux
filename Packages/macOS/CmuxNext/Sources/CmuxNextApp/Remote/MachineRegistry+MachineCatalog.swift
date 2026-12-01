import CmuxNextApps
import CmuxNextDaemon

extension MachineRegistry {
    func agentInventoryWatchRoutes() -> [AgentInventoryWatchRoute] {
        daemons.compactMap { daemon in
            let admitted = self.daemon(machine: daemon.machineID) === daemon
            let state = daemon.store.connectionState
            let epoch = daemon.store.connectionEpoch
            guard admitted, !daemon.policyBlock.isBlocked, case .connected = state,
                  let machine = daemon.identity?.machineResourceID, let connection = daemon.connection else { return nil }
            return AgentInventoryWatchRoute(machine: machine, connection: connection, epoch: epoch, events: daemon.store.sideEvents)
        }
    }

    func catalogSource() -> MachineCatalogSource? {
        guard let owner = local.identity?.machineResourceID, let connection = local.connection,
              !local.policyBlock.isBlocked, case .connected = local.store.connectionState else { return nil }
        return MachineCatalogSource(owner: owner, writer: connection, epoch: local.store.connectionEpoch, machines: catalogRecords())
    }

    func agentInventoryRoutes() -> [AgentInventoryRoute] {
        daemons.map { daemon in
            AgentInventoryRoute(machineID: daemon.identity?.machineResourceID, reader: daemon.connection,
                                allowed: !daemon.policyBlock.isBlocked && self.daemon(machine: daemon.machineID) === daemon,
                                isDefault: daemon.isLocal)
        }
    }

    func catalogRecords() -> [MachineCatalogRecord] {
        remoteDaemons.compactMap { daemon -> MachineCatalogRecord? in
            let admitted = self.daemon(machine: daemon.machineID) === daemon
            guard let identity = daemon.identity, let id = identity.machineResourceID else { return nil }
            let origin: MachineCatalogRecord.Origin = sshSession(daemon.machineID) != nil ? .ssh : .server
            let ready: Bool = if case .connected = daemon.store.connectionState { daemon.connection != nil } else { false }
            guard admitted, !daemon.policyBlock.isBlocked else { return nil }
            return MachineCatalogRecord(id: id, name: machineName(daemon.machineID) ?? id.rawValue,
                                        origin: origin, status: ready ? .running : .unavailable,
                                        platform: identity.machinePlatform, capabilities: identity.machineCapabilities)
        }
    }
}
