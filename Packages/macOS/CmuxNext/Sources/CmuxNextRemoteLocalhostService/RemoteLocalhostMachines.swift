public import CmuxNextActions
public import CmuxNextDaemon

/// The subset of a daemon service that remote localhost routing and personal-state writes need.
@MainActor
public protocol RemoteLocalhostDaemon: AnyObject, Sendable {
    var machineID: String { get }
    var isLocal: Bool { get }
    var store: DaemonStore { get }
    var identity: DaemonIdentity? { get }
    func supports(_ capability: String) -> Bool
    func endpoint() async throws -> DaemonEndpoint
    func send(_ label: String, _ body: @escaping @Sendable (isolated DaemonConnection) async throws -> Void)
    func failure(_ label: String, _ body: @Sendable (isolated DaemonConnection) async throws -> Void) async -> ActionWorkFailure?
}

/// The app's machines as remote localhost sees them (the app's
/// `MachineRegistry`): which daemon holds a tab, each machine's badge name
/// and where the person's own choices live.
@MainActor
public protocol RemoteLocalhostMachines: AnyObject {
    /// This Mac's daemon, home of personal state.
    var localRemoteDaemon: any RemoteLocalhostDaemon { get }
    var allLocalhostDaemons: [any RemoteLocalhostDaemon] { get }
    func remoteDaemon(forTab tab: TabModel) -> any RemoteLocalhostDaemon
    func remoteDaemon(machine machineID: String) -> (any RemoteLocalhostDaemon)?
    func machineBadge(_ machineID: String) -> String?
    /// Workspace `id`'s personal-state address: the session that owns it and its key.
    func personalAddress(ofWorkspace id: String) -> (session: String, key: String)?
    /// The badge name of Cloud machine `machineID`, matched without case (Open Desktop's URL
    /// carries the id lowercased); nil for an unknown machine.
    func cloudMachineBadge(machine machineID: String) -> String?
    /// Whether `machineID` is an SSH host (`cmux ssh`): its browser tabs browse through it by default, and its egress
    /// switch draws a computer, not a cloud (cmux#76980).
    func isSSHMachine(_ machineID: String) -> Bool
    /// Whether `machineID` is a Cloud machine.
    func isCloudMachine(_ machineID: String) -> Bool
}

extension RemoteLocalhostMachines {
    public func cloudMachineBadge(machine machineID: String) -> String? { machineBadge(machineID) }
    public func isSSHMachine(_ machineID: String) -> Bool { false }
    public func isCloudMachine(_ machineID: String) -> Bool { false }
}
