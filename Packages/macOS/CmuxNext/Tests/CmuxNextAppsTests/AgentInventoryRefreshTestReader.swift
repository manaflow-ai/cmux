import CmuxNextApps
import CmuxNextDaemon

/// Keeps explicit refreshes distinguishable from ordinary cache reads.
actor AgentInventoryRefreshTestReader: AgentInventoryReader {
    let snapshot: AgentHarnessInventory
    let error: DaemonError?
    let onRefresh: @Sendable () async -> Void
    private(set) var reads: [ResourceID] = []
    private(set) var refreshes: [ResourceID] = []

    init(snapshot: AgentHarnessInventory, error: DaemonError? = nil,
         onRefresh: @escaping @Sendable () async -> Void = {}) {
        self.snapshot = snapshot
        self.error = error
        self.onRefresh = onRefresh
    }

    func readAgentInventory(machine: ResourceID) async throws -> AgentHarnessInventory {
        reads.append(machine)
        return snapshot
    }

    func refreshAgentInventory(machine: ResourceID) async throws -> AgentHarnessInventory {
        refreshes.append(machine)
        await onRefresh()
        if let error { throw error }
        return snapshot
    }
}
