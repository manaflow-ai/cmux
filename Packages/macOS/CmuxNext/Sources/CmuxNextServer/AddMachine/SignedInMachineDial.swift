import CmuxNextCompat
public import CmuxNextRemote
import CmuxNextWakeups
import Observation

/// New Workspace on a joined Mac the app reaches only through the hub (cut 1 of the remote plan,
/// hq#11046). The hub route came from the acpmux agent daemon (`machine_routes`, then a consent probe),
/// which is gone: ``open(_:)`` now answers unavailable until another route source exists. The connect
/// wait and the kept routes stay for that source.
@MainActor
public struct SignedInMachineDial {
    /// How long the route's session may take to connect after the probe passed.
    public static let connectLimit: Duration = .seconds(20)

    /// Shows `reach` as a server for the joined machine `joined` (its id) and connects it; false: not now
    /// (signed out).
    let openRoute: @MainActor (_ reach: ServerReach, _ joined: String) -> Bool
    /// Whether the session of a machine id is connected; nil once there is none.
    let isConnected: @MainActor (_ machineID: String) -> Bool?
    /// New Workspace on a machine id (`workspace.newOnMachine`); false when it did not run.
    let newWorkspace: @MainActor (_ machineID: String) -> Bool

    public init(openRoute: @escaping @MainActor (ServerReach, String) -> Bool,
                isConnected: @escaping @MainActor (String) -> Bool?,
                newWorkspace: @escaping @MainActor (String) -> Bool) {
        self.openRoute = openRoute
        self.isConnected = isConnected
        self.newWorkspace = newWorkspace
    }

    public func open(_ machine: JoinedMachine) async -> JoinedDialAnswer {
        .unavailable("machine.unlisted")
    }

    /// Whether the session of `machineID` connects within `limit`: event-driven, on its connection state
    /// and one deadline.
    func connected(_ machineID: String, within limit: Duration) async -> Bool {
        let deadline = DialDeadline()
        let timer = DemandTimer(owner: "machines.signed-in-connect")
        timer.schedule(after: limit) { @MainActor in deadline.passed = true }
        defer { timer.cancel() }
        let isConnected = isConnected
        for await state in ObservationStream({ () -> DialWait in
            if deadline.passed { return .gone }
            return isConnected(machineID).map { $0 ? .connected : .pending } ?? .gone
        }) {
            switch state {
            case .connected: return true
            case .gone: return false
            case .pending: continue
            }
        }
        return false
    }
}

/// Where ``SignedInMachineDial/connected(_:within:)`` stands.
nonisolated enum DialWait: Equatable, Sendable { case pending, connected, gone }

/// The connect wait's deadline, observed beside the connection state.
@MainActor @Observable final class DialDeadline {
    var passed = false
}

/// The joined Macs reached through the hub that the person opened a workspace on, in the app's servers
/// (`ServerReachService`): kept across reads of the paired servers until the account changes.
@MainActor
public final class SignedInMachineRoutes {
    /// A server's machine id to the joined machine's id (`JoinedMachine.id`): its Machines row stays that
    /// joined machine's, under Joined (`MachineSectionRow.rows`).
    public private(set) var joinedByMachine: [String: String] = [:]
    private var reaches: [String: ServerReach] = [:]

    public init() {}

    public func record(_ reach: ServerReach, joined: String) {
        reaches[reach.machineID] = reach
        joinedByMachine[reach.machineID] = joined
    }

    /// The account changed: none is kept.
    public func clear() {
        reaches = [:]
        joinedByMachine = [:]
    }

    /// The kept routes `desired` (a read's paired servers) leaves out, which the read must not remove.
    public func kept(beyond desired: [ServerReach]) -> [ServerReach] {
        reaches.values.filter { reach in !desired.contains { $0.machineID == reach.machineID } }
            .sorted { $0.machineID < $1.machineID }
    }
}
