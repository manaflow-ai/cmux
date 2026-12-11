public import CmuxNextCloud
public import CmuxNextDaemon
public import CmuxNextWakeups
import Foundation
public import Observation

/// One cmux Cloud machine that a workspace of a Cloud Space booted (S20-S26): its own daemon tree, reached on
/// the same remote-daemon path as an SSH machine (a ``DaemonService`` in the registry's remote daemons). Each
/// connection asks `cloud.machine.connect` for the link's local socket; the Cloud app server carries that socket
/// over the Mac's carrier (``CloudCarrierHub``), so there is no second transport.
///
/// `owner` is the workspace that booted it: only that workspace's close, archive, reopen or delete moves the
/// machine's life (``CloudSpaceMachines``). A pane of this machine in another workspace never does.
@MainActor @Observable
public final class CloudSpaceMachine {
    public let machineID: String
    /// The workspace key that booted this machine.
    public let owner: String
    public let environment: String
    /// The sidebar name: the environment's name when the Space stored one.
    public let label: String
    public let daemon: DaemonService
    /// The machine's last status word (`provisioning`, `starting`, `running`, `pausing`, `paused`, `deleting`, …),
    /// from `cloud.machine.watch` events and this app's own life steps. Never read on a timer.
    public internal(set) var status: String
    /// The last refusal of a life step, shown in the header's tooltip; nil after a step succeeds.
    public internal(set) var problem: String?
    @ObservationIgnored private var started = false

    public init(machineID: String, owner: String, environment: String, label: String, status: String,
                mainWork: MainWorkScheduler) {
        self.machineID = machineID
        self.owner = owner
        self.environment = environment
        self.label = label
        self.status = status
        daemon = DaemonService(machineID: machineID, echoesPlacementShift: true, mainWork: mainWork)
    }

    /// Starts the daemon connection, or wakes its retry when it already runs. A cold machine's first dial can
    /// take minutes (the boot and the daemon's start), so the handshake gets the longer deadline.
    /// - Parameters:
    ///   - op: The Cloud app server's ops.
    ///   - local: This Mac's own daemon identity; a link that leads back to it is refused.
    public func connect(op: @escaping CloudAppOp, local: @escaping @MainActor () -> DaemonIdentity?) {
        guard started else {
            started = true
            let machine = machineID
            // A paused machine is never dialed by a retry: `cloud.machine.connect` would start it again.
            let remote: @Sendable () async throws -> String = { [weak self] in
                guard await self?.isDialable == true else { throw CloudLinkError.notUp(state: "paused") }
                return try await Self.socket(machine, op: op)
            }
            daemon.start(remote: remote, requiredCapabilities: DaemonCapability.nativeRemoteRequired,
                         admit: { identity in try identity.checkNotLocal(local: local()) }, handshake: .seconds(182))
            return
        }
        daemon.retryWake.fire()
    }

    /// Whether a connection may dial now: not while the machine pauses, is paused or goes away.
    public var isDialable: Bool { !Self.parkedStatuses.contains(status) }

    /// The statuses in which the machine has no daemon to reach.
    public static let parkedStatuses: Set<String> = ["pausing", "paused", "stopped", "deleting", "destroyed"]

    /// Drops the connection; the next ``connect(op:local:)`` starts it again.
    public func disconnect() {
        daemon.shutdownConnection()
        started = false
    }

    /// The link's local socket of `machine`: `cloud.machine.connect` (idempotent while the link is up; it starts a
    /// paused machine).
    nonisolated static func socket(_ machine: String, op: CloudAppOp) async throws -> String {
        let answer = try await op("cloud.machine.connect", .object(["machine": .string(machine)]), UUID().uuidString, .script)
        guard let socket = answer["socket"]?.stringValue, !socket.isEmpty else {
            throw CloudLinkError.invalidAnswer("cloud.machine.connect answered no socket")
        }
        return socket
    }
}
