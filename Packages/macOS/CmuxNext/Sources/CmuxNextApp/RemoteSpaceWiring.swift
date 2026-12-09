import CmuxNextActions
import CmuxNextAppCore
import CmuxNextBridge
import CmuxNextCloud
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextPalette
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
    /// The app's services, which own this wiring (`AppServices.remoteSpaces`): weak, so the two make no cycle.
    private weak var services: AppServices?
    // AppServices' own `let`s this wiring needs past init, held here so no path needs `services` unwrapped.
    private let registry: ActionRegistry
    private let roomDefaults: RoomDefaultsUpdates
    private let machines: MachineRegistry
    private let work: BackgroundWork

    init(services: AppServices) {
        self.services = services
        registry = services.registry
        roomDefaults = services.roomDefaults
        machines = services.machines
        work = services.work
    }

    /// The host list both the Remote Group ask and the Create a Space page's Computer row offer.
    private(set) lazy var hosts: RemoteHostCatalog = {
        let cli = (try? DaemonLauncher.resolveBinary(bundle: .main, environment: ProcessInfo.processInfo.environment))
            .map { HostCLI(binary: $0, environment: SSHService.environment) }
        let work = work, home = FileManager.default.homeDirectoryForCurrentUser
        let catalog = RemoteHostCatalog(
            connected: { [machines] in machines.ssh.map(\.host.destination.description) },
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
        if let machine { return ((machine.targetValue?.id ?? machine.stringValue).flatMap(machines.daemon(machine:)), false, nil) }
        let resolution = coordinator.resolution(for: space)
        guard resolution.isRemote else { return (nil, false, nil) }
        guard case .cloud = resolution else { return (coordinator.daemonOrWait(for: space, windowID: windowID), true, nil) }
        guard let cloud = services?.cloud else { return (nil, true, nil) }
        return (nil, true, cloudSpace.newWorkspaceRefusal(signedIn: cloud.isSignedIn, unavailableReason: cloud.unavailableReason,
                                                          byPerson: ActionRunScope.isPersonsAction()))
    }

    /// New Workspace in a Cloud Space (S20-S26): its row shows at once as Starting…, a new machine boots from the Space's
    /// environment, and the workspace opens on that machine in `window`, pinned to the Space. A failure removes the row
    /// and says the service's reason; it never opens on This Mac. False when `space` is no Cloud Space.
    func startCloudWorkspace(_ spawn: WorkspaceSpawn, space: ProfileID, window: String?) -> Bool {
        guard case .cloud(let environment, let label) = coordinator.resolution(for: space), let services else { return false }
        let spaces = services.cloud.spaceMachines, key = spawn.key ?? WorkspaceKey.generate(), name = spawn.name ?? label ?? environment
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
    var cloudSpace: CloudSpaceComputer { CloudSpaceComputer(op: services?.cloud.appOps ?? Self.noCloud) }
    /// The op once the app's services are gone (the app is quitting): every call is cancelled.
    private nonisolated static let noCloud: CloudAppOp = { _, _, _, _ in throw CancellationError() }

    /// Set Space Computer… and Set Space Folder… (``SpaceComputerActions``).
    private(set) lazy var computers = SpaceComputerActions(registry: registry, coordinator: coordinator, defaults: roomDefaults, host: .init(
        room: { [weak services] in
            guard let services else { throw CancellationError() }
            return try AppActionContext(services: services).room($0)
        },
        home: { [machines] in machines.local },
        hosts: { [weak self] in self?.hosts.choices().map { ActionEnumCase(value: $0.destination, title: $0.title) } ?? [] },
        destination: { [machines] in machines.sshSession($0)?.host.destination.description },
        pickFolder: { [weak self] in self?.pickFolder(on: $0, start: $1, title: $2, chosen: $3) ?? false }))

    /// The cmux picker over `daemon`'s folders: this Mac's, or a remote computer's through its daemon (`fs.list`),
    /// never over SSH from this app. False when the remote computer is offline or does not share its folders.
    private func pickFolder(on daemon: DaemonService, start: String?, title: String?, chosen: @escaping @MainActor (String) -> Void) -> Bool {
        let finish: ([URL]?) -> Void = { urls in urls?.first.map { chosen($0.path) } }
        guard let services else { return false }
        let startURL = start.map { URL(fileURLWithPath: $0, isDirectory: true) }, window = services.windows.active?.window
        guard !daemon.isLocal else {
            services.palette.show(page: services.viewers.picker.openPage(.init(choose: .folders, startDirectory: startURL, title: title), onFinish: finish), relativeTo: window)
            return true
        }
        guard let startURL, daemon.connection != nil, daemon.supports(FileSystemListRequest.requiredCapability ?? "") else { return false }
        let environment = PickerEnvironment(home: startURL, list: { [weak daemon] url, _, limit in
            let page = await SpaceComputerActions.folders(in: url.path, limit: limit, on: daemon)
            let failure: FolderListingFailure? = switch page.failure {
            case nil: nil
            case .notFound?: .notFound
            case .permissionDenied?: .permissionDenied
            case .notAFolder?: .notAFolder
            case .other?: .other(0)
            }
            return FolderListing(entries: page.folders.map { FolderEntry(name: $0, isDirectory: true) }, remaining: page.remaining, failure: failure)
        }, fileExists: { _ in true }, createFolder: { _ in throw CocoaError(.featureUnsupported) })
        services.palette.show(page: PickerSession(environment: environment, title: title, onFinish: finish).page(for: FolderPickerState(mode: PickerMode(kind: .open(.folders)), start: startURL)), relativeTo: window)
        return true
    }

    /// The Space dot: whether `space`'s computer needs the person (its machine link offline, sign-in, install).
    func needsAttention(_ space: ProfileID) -> Bool {
        coordinator.needsAttention(space) { [weak services] in services?.machines.sshSession($0)?.linkStatus.needsAttention }
    }

    /// Which computer each Space runs on.
    private(set) lazy var coordinator = RemoteSpaceCoordinator(host: RemoteSpaceCoordinator.Host(
        localDaemon: { [machines] in machines.local },
        daemonForSession: { [weak services] in services?.machines.daemon(session: $0) },
        daemonForMachine: { [weak services] in services?.machines.daemon(machine: $0) },
        machineName: { [weak services] in services?.machines.machineName($0) },
        machineIDForRecord: { MachineRegistry.machineID(transport: $0.transport) },
        connectSSH: { [weak services] destination, offerInstall in
            guard let services else { throw CancellationError() }
            let session = try services.ssh.connect(destination: destination, session: nil, offerInstall: offerInstall, byPerson: true)
            return RemoteSpaceCoordinator.ConnectedSSH(machineID: session.machineID, label: session.host.label, daemon: session.daemon)
        },
        reconnectMachine: { [weak services] id in // G5: only a person takes over a waiting session
            if let services, let session = services.machines.sshSession(id) { services.ssh.reconnect(session, byPerson: ActionRunScope.isPersonsOwnAction()) }
        },
        arrivalDeadline: { [weak services] id in services.flatMap { s in s.machines.sshSession(id).flatMap { !s.ssh.policyDisabled && $0.autoConnect && !$0.waitsForUser ? SSHMachineLink.personDeadline : nil } } },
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
