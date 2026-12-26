import CmuxNextBridge
import CmuxNextCloud
import CmuxNextDaemon
import CmuxNextRemote
import CmuxNextServer
import CmuxNextSidebar
import CmuxNextWorkspaceRepair
import Foundation
import Observation
import CmuxNextWakeups

/// One paired server whose Chief brain session the app shows
/// (`ServerReach`): its own tree and sidebar section, named after the
/// server. Over the `ssh` route the link is an `SSHMachineSession` (the
/// same carrier as SSH machines, attaching to the brain's daemon socket);
/// over the `unix` route (the server is this Mac) the daemon connects to
/// the brain's socket directly. Never offers to install anything: the
/// brain's binaries belong to its installer.
@Observable
final class ServerMachineSession {
    let reach: ServerReach
    var machineID: String { reach.machineID }
    var name: String { reach.name }
    let daemon: DaemonService
    /// The SSH carrier (route `ssh`), nil for a server on this Mac.
    @ObservationIgnored let link: SSHMachineSession?
    @ObservationIgnored let emptyWorkspaces: EmptyWorkspaceRepair
    /// The way in to another of the person's Macs (route `joined`), nil for every other server.
    @ObservationIgnored let joinedRoute: JoinedMacRoute?
    /// That Mac's own sidebar arrangement (its groups, order and pins), nil for every other server.
    @ObservationIgnored let arrangement: SidebarDocMirror?
    /// This Mac's own daemon identity: a route that leads back to it is refused.
    @ObservationIgnored private let localIdentity: @MainActor () -> DaemonIdentity?
    /// Connect at launch: true until the user disconnects (kept in the registry).
    var autoConnect = true
    @ObservationIgnored private var started = false
    /// Final removal or replacement fences callbacks that retain this object.
    @ObservationIgnored private var retired = false

    /// Runs when an overlay connection ends (EOF or heartbeat), so the
    /// route is re-resolved at once (a crashed link falls back).
    @ObservationIgnored var onOverlayEnded: (@MainActor () -> Void)?

    /// The app's own bundled `cmux` (overlay route bridge), nil when missing.
    @ObservationIgnored private let cli: URL?

    /// - Parameter mainWork: The app's main-thread scheduler (the local daemon's), for the server's event batches.
    init(reach: ServerReach, binary: URL?, paths: SSHPaths, environment: @escaping @Sendable () async -> [String: String],
         localIdentity: @escaping @MainActor () -> DaemonIdentity?, cli: URL? = nil, mainWork: MainWorkScheduler,
         joinedRoute: JoinedMacRoute? = nil) {
        self.reach = reach
        self.joinedRoute = joinedRoute
        self.cli = cli
        self.localIdentity = localIdentity
        switch reach.route {
        case .ssh(let host):
            let link = binary.map { SSHMachineSession(host: host, binary: $0, paths: paths, environment: environment, machineID: reach.machineID,
                                                      mainWork: mainWork) }
            self.link = link
            daemon = link?.daemon ?? DaemonService(machineID: reach.machineID, echoesPlacementShift: true, mainWork: mainWork)
        case .unix, .overlay, .joined:
            link = nil
            daemon = DaemonService(machineID: reach.machineID, echoesPlacementShift: true, mainWork: mainWork)
        }
        emptyWorkspaces = link?.emptyWorkspaces ?? EmptyWorkspaceRepair(daemon: daemon)
        guard reach.joinedMac != nil else {
            arrangement = nil
            return
        }
        // Another Mac's own app shows these workspaces: it repairs or closes its emptied ones.
        emptyWorkspaces.keepsEmpty = { _ in true }
        arrangement = SidebarDocMirror(of: daemon.store, connection: { [weak daemon] in daemon?.connection })
    }

    /// Starts connecting; never blocks: an offline server shows its state in
    /// the sidebar while the daemon loop waits for an event.
    func connect() {
        guard !retired else { return }
        autoConnect = true
        switch reach.route {
        case .ssh:
            if let link { link.connect() } else { daemon.store.markFailed(RemoteStrings.noClient) }
        case .unix(let path):
            // Wait for the home daemon's identity (ServerReachService connects again then).
            guard localIdentity() != nil else { return }
            guard !started else {
                daemon.retryWake.fire()
                return
            }
            started = true
            let localIdentity = localIdentity
            daemon.start(remote: { path }, admit: { identity in
                // The brain's daemon is its own session, never this Mac's home daemon (fails closed).
                try identity.checkNotLocal(local: localIdentity())
            })
        case .overlay(let linkSocket):
            guard localIdentity() != nil else { return }
            guard !started else {
                daemon.retryWake.fire()
                return
            }
            started = true
            let localIdentity = localIdentity
            guard let cli else {
                daemon.store.markFailed(RemoteStrings.noClient)
                return
            }
            // Each connection runs the bundled `cmux link dial` for the
            // server's owner session; the server refuses anyone but its owner.
            let bridge = DaemonBridge(executable: cli.path, arguments: reach.dialArguments(linkSocket: linkSocket))
            daemon.start(remote: { linkSocket }, bridge: bridge, admit: { identity in
                try identity.checkNotLocal(local: localIdentity())
            }, onEnd: { [weak self] in self?.onOverlayEnded?() })
        case .joined:
            guard localIdentity() != nil else { return }
            guard let joinedRoute else {
                daemon.store.markFailed(RemoteStrings.noClient)
                return
            }
            guard !started else {
                daemon.retryWake.fire()
                return
            }
            started = true
            let localIdentity = localIdentity, name = name
            daemon.start(remote: {
                do throws(JoinedRouteRefused) {
                    return try await joinedRoute.socket()
                } catch {
                    let reason = error.answer.reason(name: name) ?? name
                    // Blocked waits for an event, never a timer; the rest may pass on a retry.
                    throw error.answer.waitsForPerson ? DaemonError.endpointBlocked(reason) : .connectionClosed(reason: reason)
                }
            }, admit: { identity in
                try identity.checkNotLocal(local: localIdentity())
            })
        }
    }

    /// A person's Open or Reconnect: a joined Mac that refused before is asked again.
    func reconnectForPerson() {
        guard !retired else { return }
        joinedRoute?.personAsked()
        if started || link != nil { wake() } else { connect() }
    }

    func wake() {
        guard !retired else { return }
        if let link { link.wake(.user) } else { daemon.retryWake.fire() }
    }

    /// Drops the connection but keeps the session listed (policy off).
    func disconnect() {
        if let link { link.disconnect(keepAutoConnect: true) } else { daemon.shutdownConnection() }
        started = false
    }

    /// Ends the session for good (pairing removed, sign-out, quit).
    func close() {
        retired = true
        if let link { link.close() } else { daemon.shutdownConnection() }
        arrangement?.close()
        started = false
    }
}
