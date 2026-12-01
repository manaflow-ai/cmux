import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextRemote
import CmuxNextWorkspaceRepair
import Foundation
import Observation

/// Every daemon tree the app shows: the local daemon plus one connection per
/// SSH machine (`SSHService`) and per paired server (`ServerReachService`).
@Observable
final class MachineRegistry {
    static let localID = "local"

    static func isCloudMachineID(_ machineID: String) -> Bool {
        false
    }

    static func homeNamesAccount(_ machineID: String) -> Bool {
        machineID == localID
    }

    let local: DaemonService
    /// SSH machines in the order they were added.
    private(set) var ssh = KeyedList<SSHMachineSession>()
    /// Paired servers whose Chief brain session the app shows (`ServerReachService`).
    private(set) var servers = KeyedList<ServerMachineSession>()

    @ObservationIgnored var isFeatureDisabled: (ActionFeature) -> Bool = { _ in false }
    @ObservationIgnored var onDaemonRemoved: (@MainActor (DaemonService) -> Void)?

    let updates: DaemonUpdateBoard

    init(local: DaemonService, updates: DaemonUpdateBoard = DaemonUpdateBoard()) {
        self.local = local
        self.updates = updates
    }

    var daemons: [DaemonService] { [local] + remoteDaemons }

    var remoteDaemons: [DaemonService] { ssh.map(\.daemon) + servers.map(\.daemon) }

    func sshSession(_ machineID: String) -> SSHMachineSession? {
        ssh[key: machineID]
    }

    func server(_ machineID: String) -> ServerMachineSession? {
        servers[key: machineID]
    }

    func anyDaemon(machine machineID: String) -> DaemonService? {
        machineID == Self.localID ? local : sshSession(machineID)?.daemon ?? server(machineID)?.daemon
    }

    func daemon(machine machineID: String) -> DaemonService? {
        if machineID == Self.localID { return local }
        return isFeatureDisabled(.remoteHosts) ? nil : sshSession(machineID)?.daemon ?? server(machineID)?.daemon
    }

    func emptyWorkspaceRepair(_ machineID: String?, local fallback: EmptyWorkspaceRepair) -> EmptyWorkspaceRepair {
        guard let machineID else { return fallback }
        return sshSession(machineID)?.emptyWorkspaces ?? server(machineID)?.emptyWorkspaces ?? fallback
    }

    func machineBadge(_ machineID: String) -> String? {
        sshSession(machineID)?.host.destination.displayName ?? server(machineID)?.name
    }

    func tabBadge(_ machineID: String) -> String? {
        if let server = server(machineID), case .unix = server.reach.route { return nil }
        return machineBadge(machineID)
    }

    func machineName(_ machineID: String) -> String? {
        sshSession(machineID)?.host.label ?? server(machineID)?.name
    }

    func tabColorName(_ machineID: String?, badge: String?) -> String? {
        guard let machineID, let badge, badge == machineBadge(machineID) else { return nil }
        return machineName(machineID)
    }

    func compatibility(of daemon: DaemonService) -> DaemonCompatibility? {
        guard !daemon.isLocal else { return daemon.compatibility }
        var notNeeded = Set(DaemonCapability.homeOnly)
        notNeeded.insert(DaemonCapability.terminalReaperActive.rawValue)
        if local.supports(DaemonCapability.profiles.rawValue) { notNeeded.formUnion(DaemonCapability.personalOnHome) }
        return daemon.compatibility(notNeeded: notNeeded)
    }

    func daemon(session sessionID: String) -> DaemonService? {
        let wanted = sessionID.lowercased()
        return local.identity?.sessionID == wanted ? local : firstRemote { $0.identity?.sessionID == wanted }
    }

    func daemon(forWorkspace id: String) -> DaemonService? { workspace(id: id)?.1 }
    func daemon(holding w: WorkspaceModel) -> DaemonService? { local.store.holds(w) ? local : firstRemote { $0.store.holds(w) } }

    func workspace(id: String) -> (WorkspaceModel, DaemonService)? {
        if let workspace = local.store.workspace(id: id) { return (workspace, local) }
        return firstRemote { $0.store.workspace(id: id) != nil }.flatMap { daemon in daemon.store.workspace(id: id).map { ($0, daemon) } }
    }

    func daemon(forPane pane: PaneModel) -> DaemonService { local.store.pane(pane.handle) === pane ? local : firstRemote { $0.store.pane(pane.handle) === pane } ?? local }

    func daemon(forTab tab: TabModel) -> DaemonService { local.store.tab(surface: tab.surface) === tab ? local : firstRemote { $0.store.tab(surface: tab.surface) === tab } ?? local }

    func firstRemote(where holds: (DaemonService) -> Bool) -> DaemonService? {
        ssh.lazy.map(\.daemon).first(where: holds) ?? servers.lazy.map(\.daemon).first(where: holds)
    }

    func agentDaemon(forTab tab: TabModel) throws(MachineRoutingRefusal) -> DaemonService {
        let daemon = daemon(forTab: tab)
        let host = tab.agentSession?.host ?? ""
        guard !daemon.isLocal else { throw MachineRoutingRefusal(host: host, machineID: daemon.machineID) }
        if host.hasPrefix(Self.registryHostPrefix) {
            let named = host.dropFirst(Self.registryHostPrefix.count).lowercased()
            guard let own = daemon.store.registryID ?? daemon.identity?.sessionID, own.lowercased() == named else {
                throw MachineRoutingRefusal(host: host, machineID: daemon.machineID)
            }
        }
        return daemon
    }

    nonisolated static let registryHostPrefix = "registry:"

    var allWorkspaces: [(WorkspaceModel, DaemonService)] {
        daemons.flatMap { daemon in daemon.store.workspaces.map { ($0, daemon) } }
    }

    // MARK: SSH sessions (SSHService only)

    func add(_ session: SSHMachineSession) {
        guard sshSession(session.machineID) == nil else { return }
        ssh.append(session, key: session.machineID)
    }

    func removeSSH(_ machineID: String) -> SSHMachineSession? {
        guard let removed = ssh.remove(key: machineID) else { return nil }
        onDaemonRemoved?(removed.daemon)
        return removed
    }

    // MARK: Servers (ServerReachService only)

    func add(_ session: ServerMachineSession) {
        guard server(session.machineID) == nil else { return }
        servers.append(session, key: session.machineID)
    }

    func removeServer(_ machineID: String) -> ServerMachineSession? {
        guard let removed = servers.remove(key: machineID) else { return nil }
        onDaemonRemoved?(removed.daemon)
        return removed
    }
}

nonisolated struct MachineRoutingRefusal: Error, Equatable {
    let host: String
    let machineID: String
}
