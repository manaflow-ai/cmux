import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextCloud
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextRemote
import CmuxNextWorkspaceRepair
import Foundation
import Observation

/// Every daemon tree the app shows: the local daemon plus one connection per
/// Cloud machine, per SSH machine (`SSHService`) and per paired server
/// (`ServerReachService`). Each is a separate tree
/// with its own store, shown as its own sidebar section. Workspaces never mix machines (REWRITE.md "no
/// mixed-machine workspaces in v1"), so a workspace, pane, or tab resolves
/// to exactly one daemon, and every command for it goes there.
@Observable
final class MachineRegistry {
    static let localID = "local"

    /// Whether `machineID` names a Cloud machine. A machine that is not in the registry has no typed
    /// kind here, so the id decides: SSH machines are `ssh-…` (`SSHHost.machineID`), paired servers
    /// `server-…` (`ServerReach.machineID`), this Mac `local`; every other id is a Cloud machine.
    static func isCloudMachineID(_ machineID: String) -> Bool {
        machineID != localID && !nonCloudIDPrefixes.contains { machineID.hasPrefix($0) }
    }

    /// Whether an idle shell at `machineID`'s home names its account, not the work (`SidebarMapping.homeNamesAccount`):
    /// this Mac and a Cloud machine, never an SSH computer or a paired server.
    static func homeNamesAccount(_ machineID: String) -> Bool { machineID == localID || isCloudMachineID(machineID) }

    /// The id prefixes of machines that are not Cloud machines, from the types that make their ids.
    private static let nonCloudIDPrefixes = [SSHHost.machineIDPrefix, ServerReach.machineIDPrefix]

    let local: DaemonService
    @ObservationIgnored let reopenCoordinator = ReopenCoordinator()
    /// The account's Cloud plan limits from `cloud.plan.get`.
    var cloudLimits: CloudMachineLimits?
    /// SSH machines in the order they were added.
    private(set) var ssh = KeyedList<SSHMachineSession>()
    /// Paired servers whose Chief brain session the app shows (`ServerReachService`).
    private var serverList = KeyedList<ServerMachineSession>()

    /// Whether an administrator turned off a feature (`DisabledFeatures`):
    /// a Cloud machine is not reachable with `cloud` off, an SSH machine
    /// not with `remoteHosts` off, so no path opens work on it.
    @ObservationIgnored var isFeatureDisabled: (ActionFeature) -> Bool = { _ in false }
    /// A machine left the registry (forgotten, deleted, unpaired): its
    /// connections that live outside its session close (cx-2cob slice 2:
    /// the forwarding connection and the browser runtimes on it).
    @ObservationIgnored var onDaemonRemoved: (@MainActor (DaemonService) -> Void)?

    /// Every machine's daemon update state (the app's ``DaemonUpdates/board``; a test's registry has its own).
    let updates: DaemonUpdateBoard

    init(local: DaemonService, updates: DaemonUpdateBoard = DaemonUpdateBoard()) {
        self.local = local
        self.updates = updates
    }

    /// Local first, then SSH machines, then servers; without another of the person's Macs, as every list here
    /// that names no ``MachineUse``.
    var daemons: [DaemonService] { daemons(for: .act) }
    var remoteDaemons: [DaemonService] { remoteDaemons(for: .act) }
    var servers: [ServerMachineSession] { servers(for: .act) }
    var allWorkspaces: [(WorkspaceModel, DaemonService)] { allWorkspaces(for: .act) }

    func daemons(for use: MachineUse) -> [DaemonService] { [local] + remoteDaemons(for: use) }
    func remoteDaemons(for use: MachineUse) -> [DaemonService] { ssh.map(\.daemon).filter { use.reachesJoinedMac || !$0.isAnotherMac } + servers(for: use).map(\.daemon) }
    func servers(for use: MachineUse) -> [ServerMachineSession] { serverList.filter { use.reaches(machineID: $0.machineID) } }
    /// Every workspace, local first; another machine's private ones stay that machine's.
    func allWorkspaces(for use: MachineUse) -> [(WorkspaceModel, DaemonService)] {
        daemons(for: use).flatMap { daemon in daemon.store.workspaces.filter { daemon.isLocal || !$0.ephemeral }.map { ($0, daemon) } }
    }

    func sshSession(_ machineID: String) -> SSHMachineSession? {
        ssh[key: machineID]
    }

    func server(_ machineID: String) -> ServerMachineSession? { serverList[key: machineID] }

    /// Another Mac's own sidebar arrangement, nil for a machine this app arranges.
    func arrangement(_ machineID: String) -> SidebarDocMirror? { sshSession(machineID)?.arrangement ?? server(machineID)?.arrangement }

    /// The machine's daemon even while its feature is turned off (its
    /// endpoint refuses); for routing that must not fall back to this Mac.
    func anyDaemon(machine machineID: String) -> DaemonService? {
        machineID == Self.localID ? local : sshSession(machineID)?.daemon ?? server(machineID)?.daemon
    }

    func daemon(machine machineID: String) -> DaemonService? {
        if machineID == Self.localID { return local }
        // A server's session rides the remote-hosts carrier.
        return isFeatureDisabled(.remoteHosts) ? nil : sshSession(machineID)?.daemon ?? server(machineID)?.daemon
    }

    /// The empty-workspace repair of `machineID` (the local one for local
    /// or an unknown machine).
    func emptyWorkspaceRepair(_ machineID: String?, local fallback: EmptyWorkspaceRepair) -> EmptyWorkspaceRepair {
        guard let machineID else { return fallback }
        return sshSession(machineID)?.emptyWorkspaces ?? server(machineID)?.emptyWorkspaces ?? fallback
    }

    /// The short name on a remote machine's tabs: the host (never the
    /// session), or the server's name.
    func machineBadge(_ machineID: String) -> String? {
        sshSession(machineID)?.host.destination.displayName ?? server(machineID)?.name
    }

    /// The machine name on the tabs of `machineID`'s tree: nil for a tree that runs on this
    /// Mac (2026-10-20: every Chief subagent tab wore "Chief"). The Chief owner daemon and a
    /// server that is this Mac are reached at a Unix socket here; their tabs run on this Mac.
    func tabBadge(_ machineID: String) -> String? {
        if let server = server(machineID), case .unix = server.reach.route { return nil }
        return machineBadge(machineID)
    }

    /// The sidebar name of a remote machine, nil for local.
    func machineName(_ machineID: String) -> String? {
        sshSession(machineID)?.host.label ?? server(machineID)?.name
    }

    /// The name a tab's machine badge takes its color from (`TabItem.machineName`): the sidebar
    /// name of `machineID` when `badge` is that machine's short name (an SSH host's badge shows
    /// its destination, the sidebar its label), so the tab wears its rows' MachineColor. Nil for
    /// any other badge (a "this Mac" chip) or a machine not known here: the badge's own text.
    func tabColorName(_ machineID: String?, badge: String?) -> String? {
        guard let machineID, let badge, badge == machineBadge(machineID) else { return nil }
        return machineName(machineID)
    }

    /// What `daemon` can do for the app. A remote daemon never needs the
    /// home-only capabilities, nor, once the local daemon keeps personal
    /// state (`profiles-v1`), workspace groups and saved tab groups.
    /// `terminal-reaper-active-v1` says how a daemon was started (with a
    /// reap grace), not what its build serves: a remote daemon that the SSH
    /// bootstrap starts never has it, and tab close handles both cases, so
    /// its absence is not "update this machine" (cx-z0uk: a daemon installed
    /// from the app's own tree still read as limited).
    func compatibility(of daemon: DaemonService) -> DaemonCompatibility? {
        guard !daemon.isLocal else { return daemon.compatibility }
        return daemon.compatibility(notNeeded: DaemonService.remoteNotNeeded(personalOnHome: local.supports(DaemonCapability.profiles.rawValue))) // memoized per handshake
    }

    /// The daemon serving session `sessionID` (its `registry_id` UUID), on
    /// any machine. Session ids are the stable key across machines: a
    /// machine's daemon can restart, be upgraded or be re-linked, and its
    /// session id stays the same.
    func daemon(session sessionID: String) -> DaemonService? {
        let wanted = sessionID.lowercased()
        return local.identity?.sessionID == wanted ? local : firstRemote { $0.identity?.sessionID == wanted } // no `daemons` array
    }

    /// The daemon whose tree holds workspace `id` (`WorkspaceModel.id`).
    func daemon(forWorkspace id: String) -> DaemonService? { workspace(id: id)?.1 }
    /// The daemon whose tree holds `workspace`, by identity: it reads no workspace list (F6).
    func daemon(holding w: WorkspaceModel) -> DaemonService? { local.store.holds(w) ? local : firstRemote { $0.store.holds(w) } }

    /// O(1) per daemon (`DaemonStore.workspace(id:)`); a remote's builds no `remoteDaemons` array (field hang b3297c7c65).
    func workspace(id: String) -> (WorkspaceModel, DaemonService)? {
        if let workspace = local.store.workspace(id: id) { return (workspace, local) } // no daemon list for the common case
        return firstRemote { $0.store.workspace(id: id) != nil }.flatMap { daemon in daemon.store.workspace(id: id).map { ($0, daemon) } }
    }

    func workspaceOwner(byPerson: Bool) -> (String) -> (WorkspaceModel, DaemonService)? { { id in self.workspace(id: id).flatMap { byPerson || $0.1.takesAutomaticChanges ? $0 : nil } } } // for a write: none on another Mac unless the person asked
    /// ``workspace(id:)`` for an observer of one workspace: a listed one comes from the indexes (no store's list is read).
    func workspace(observingID id: String) -> (WorkspaceModel, DaemonService)? {
        (local.store.workspace(indexedID: id) != nil ? local : firstRemote { $0.store.workspace(indexedID: id) != nil }).flatMap { d in d.store.workspace(indexedID: id).map { ($0, d) } } ?? workspace(id: id)
    }

    /// The daemon holding pane `pane` (by identity): this Mac's by one index lookup, else a remote's (``firstRemote(where:)``).
    func daemon(forPane pane: PaneModel) -> DaemonService { local.store.pane(pane.handle) === pane ? local : firstRemote { $0.store.pane(pane.handle) === pane } ?? local }

    /// The daemon holding `tab` by its indexed store identity; an unindexed or removed tab takes the identity fallback.
    func daemon(forTab tab: TabModel) -> DaemonService { tab.storeOwnerID.flatMap { owner in ObjectIdentifier(local.store) == owner ? local : firstRemote { ObjectIdentifier($0.store) == owner } } ?? (local.store.tab(surface: tab.surface) === tab ? local : firstRemote { $0.store.tab(surface: tab.surface) === tab } ?? local) }

    /// The first remote daemon, in `remoteDaemons` order, that `holds` accepts, a connected one first: one Mac may be here by ssh and by the account, with the same workspaces. It builds no array.
    func firstRemote(where holds: (DaemonService) -> Bool) -> DaemonService? {
        ssh.lazy.map(\.daemon).first { holds($0) && $0.store.isConnected } ?? serverList.lazy.map(\.daemon).first { holds($0) && $0.store.isConnected } ?? ssh.lazy.map(\.daemon).first(where: holds) ?? serverList.lazy.map(\.daemon).first(where: holds)
    }

    /// The daemon of agent tab `tab`, whose record names a host other than this Mac (its chat
    /// runs on another machine): the remote daemon whose tree lists it. Refused, never this Mac's
    /// daemon in its place (hq-84, cx-cmok), when this Mac's tree lists it, or when the record
    /// names a store (`registry:<id>`) other than the one listing it.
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

    /// An agent tab record's `host` naming a machine's store (cmux-tui `store_host`).
    nonisolated static let registryHostPrefix = "registry:"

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
        serverList.append(session, key: session.machineID)
    }

    func removeServer(_ machineID: String) -> ServerMachineSession? {
        guard let removed = serverList.remove(key: machineID) else { return nil }
        onDaemonRemoved?(removed.daemon)
        return removed
    }
}

extension DaemonService {
    /// Whether this app may change something there that nobody asked for now (``MachineUse/act``).
    var takesAutomaticChanges: Bool { !isAnotherMac }
    /// Whether it is another of the person's Macs: joined to the account, or an SSH machine whose session its cmux app owns.
    var isAnotherMac: Bool { servesAnotherApp || ServerReach.isJoinedMac(machineID: machineID) }
}
