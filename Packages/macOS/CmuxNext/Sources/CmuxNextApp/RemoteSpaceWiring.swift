import CmuxNextActions
import CmuxNextAppCore
import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextRemote
import CmuxNextServer
import CmuxNextSidebar
import CmuxNextWakeups
import Foundation

/// Remote Spaces and Remote Groups on this app (`AppServices.remoteSpaces`): the shared host list
/// (connected SSH machines, Tailscale peers, `~/.ssh/config` aliases) and each Space's computer
/// (``RemoteSpaceCoordinator``: `default_session_id` + `set-profile-follows`).
@MainActor
final class RemoteSpaceWiring {
    private unowned let services: AppServices

    init(services: AppServices) { self.services = services }

    /// The host list both the Remote Group ask and the Create a Space page's Computer row offer.
    private(set) lazy var hosts: RemoteHostCatalog = {
        let cli = (try? DaemonLauncher.resolveBinary(bundle: .main, environment: ProcessInfo.processInfo.environment))
            .map { HostCLI(binary: $0, environment: SSHService.environment) }
        let work = services.work, home = FileManager.default.homeDirectoryForCurrentUser
        let catalog = RemoteHostCatalog(
            connected: { [weak services] in services?.machines.ssh.map(\.host.destination.description) ?? [] },
            peers: { await cli?.candidates(probe: false).flatMap { try? HostCandidate.parseList($0) } },
            aliases: {
                (try? await work.run(.bestEffort, mayBlock: .files) {
                    SSHConfigHosts.aliases(in: home.appending(path: ".ssh"), home: home) { try? String(blockingContentsOfFile: $0, encoding: .utf8) }
                }) ?? []
            })
        // task-owner: one warm-up read so the first ask lists every host; bounded by the CLI's deadline.
        Task(priority: WorkPriority.bestEffort.taskPriority) { await catalog.reload() }
        return catalog
    }()

    /// The daemon New Workspace targets: `machine` (App machine id; the CLI's `--session`), else the remote
    /// computer of `space`, nil while it connects (the wait starts here; the space shows its workspaces once
    /// the host is up). `isRemote` is true when a Remote Space asked, so a nil daemon is a refusal, never This Mac;
    /// `refusal` is its reason when the space says one (a cmux Cloud Space, ``CloudSpaceComputer``).
    func newWorkspaceTarget(machine: ActionValue?, space: ProfileID, windowID: String?) -> (daemon: DaemonService?, isRemote: Bool, refusal: String?) {
        if let machine { return ((machine.targetValue?.id ?? machine.stringValue).flatMap(services.machines.daemon(machine:)), false, nil) }
        let resolution = coordinator.resolution(for: space)
        guard resolution.isRemote else { return (nil, false, nil) }
        guard case .cloud = resolution else { return (coordinator.daemonOrWait(for: space, windowID: windowID), true, nil) }
        return (nil, true, cloudSpace.newWorkspaceRefusal(signedIn: services.cloud.isSignedIn, unavailableReason: services.cloud.unavailableReason,
                                                          byPerson: ActionRunScope.isPersonsAction()))
    }

    /// New Workspace in a Cloud Space (S20-S26): its row shows at once as Starting…, a new machine boots from the Space's
    /// environment, and the workspace opens on that machine in `window`, pinned to the Space. A failure removes the row
    /// and says the service's reason; it never opens on This Mac. False when `space` is no Cloud Space.
    func startCloudWorkspace(_ spawn: WorkspaceSpawn, space: ProfileID, window: String?) -> Bool {
        guard case .cloud(let environment, let label) = coordinator.resolution(for: space) else { return false }
        let services = services, spaces = services.cloud.spaceMachines, key = spawn.key ?? WorkspaceKey.generate(), name = spawn.name ?? label ?? environment
        var spawn = spawn
        spawn.key = key
        spawn.profile = space
        spawn.name = name
        var face = SidebarMapping.shared.creatingRow(id: key.rawValue, machine: .local, name: name, opensPage: false)
        face.status = CloudStrings.spaceStarting
        let rows = PendingWorkspaceRows.shared, start = spawn
        if let window { rows.add(PendingWorkspaceRow(id: key.rawValue, window: window, machine: .local, face: face, slot: spawn.slot, byDefault: nil), name: name) }
        services.registry.track(spaces.open(environment: environment, label: label ?? environment, workspace: key.rawValue, name: name,
                                            ended: { rows.remove(key.rawValue) }) { _ = try await services.windows.createWorkspace(start, on: $0, into: window) })
        return true
    }

    /// A Cloud Space's environment list and refusals, over the cmux Cloud app's ops.
    var cloudSpace: CloudSpaceComputer { CloudSpaceComputer(op: services.cloud.appOps) }

    /// Which computer each Space runs on.
    private(set) lazy var coordinator = RemoteSpaceCoordinator(host: RemoteSpaceCoordinator.Host(
        localDaemon: { [unowned services] in services.machines.local },
        daemonForSession: { [weak services] in services?.machines.daemon(session: $0) },
        daemonForMachine: { [weak services] in services?.machines.daemon(machine: $0) },
        machineName: { [weak services] in services?.machines.machineName($0) },
        machineIDForRecord: { MachineRegistry.machineID(transport: $0.transport) },
        connectSSH: { [unowned services] destination, offerInstall in
            let session = try services.ssh.connect(destination: destination, session: nil, offerInstall: offerInstall, byPerson: true)
            return RemoteSpaceCoordinator.ConnectedSSH(machineID: session.machineID, label: session.host.label, daemon: session.daemon)
        },
        reconnectMachine: { [weak services] id in
            guard let services, let session = services.machines.sshSession(id) else { return }
            services.ssh.reconnect(session, byPerson: ActionRunScope.isPersonsAction()) // G5: only a person takes over a waiting session
        },
        closeTemporaryLocalWorkspace: { [weak services] id in
            guard let services else { return }
            RemoteSpaceWindows(windows: services.windows).closeTemporaryLocalWorkspace(id)
        },
        onSpaceReady: { [weak services] space, daemon, windowID in
            guard let services else { return }
            RemoteSpaceWindows(windows: services.windows).showReady(space: space, daemon: daemon, preferredWindowID: windowID)
        }
    ))
}
