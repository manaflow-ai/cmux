/// An agent tab whose record names a machine other than the daemon whose tree lists it: its chat
/// is not run, read or shown through that daemon (`MachineRegistry.agentDaemon(forTab:)`).
public nonisolated struct MachineRoutingRefusal: Error, Equatable {
    /// The tab record's host.
    public let host: String
    /// The machine whose tree lists the tab.
    public let machineID: String

    public init(host: String, machineID: String) {
        self.host = host
        self.machineID = machineID
    }
}
