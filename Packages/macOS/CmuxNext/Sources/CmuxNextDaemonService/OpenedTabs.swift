public import CmuxNextDaemon

/// Tabs the person opened or asked for in this app, by machine and surface, in memory only. A machine that started again
/// numbers its surfaces anew, so its entries count only for the daemon generation they were made under.
@MainActor public final class OpenedTabs {
    private var machines: [String: (generation: DaemonGeneration?, surfaces: Set<SurfaceID>)] = [:]

    public init() {}

    public func note(_ surface: SurfaceID, on daemon: DaemonService) {
        machines[daemon.machineID] = (daemon.store.generation, current(daemon).union([surface]))
    }

    public func holds(_ surface: SurfaceID, on daemon: DaemonService) -> Bool { current(daemon).contains(surface) }

    public func forget(_ surface: SurfaceID, on daemon: DaemonService) { machines[daemon.machineID]?.surfaces.remove(surface) }

    private func current(_ daemon: DaemonService) -> Set<SurfaceID> {
        guard let entry = machines[daemon.machineID], entry.generation == daemon.store.generation else { return [] }
        return entry.surfaces
    }
}
