/// What the app does when it goes over its machines, and the one answer to "may this act on another of the
/// person's Macs (``ServerReach/Route/joined(_:)``)?". That Mac has its own app, settings and history, so the
/// answer is no unless the use is one of the few that opening it is for.
///
/// `MachineRegistry.daemons`, `remoteDaemons`, `servers` and `allWorkspaces` are ``act``: a new loop leaves the
/// other Mac out until it names another use, and `MachineUseTests` lists every place that does.
public nonisolated enum MachineUse: String, CaseIterable, Sendable {
    /// Everything that is not below: a setting, a sync, a cleanup, history, a feed, a program's list.
    case act
    /// The machine that holds one named thing (a workspace, pane or tab), for what a person does to it.
    case find
    /// The other Mac's own rows and names in this app's windows and pickers. It changes nothing there.
    case show
    /// The link to it: connect, disconnect, remember.
    case connect

    /// Whether this use reaches another of the person's Macs.
    public var reachesJoinedMac: Bool {
        switch self {
        case .act: false
        case .find, .show, .connect: true
        }
    }

    /// Whether this use reaches the machine `machineID`; every machine but a joined Mac is reached.
    public func reaches(machineID: String) -> Bool {
        reachesJoinedMac || !ServerReach.isJoinedMac(machineID: machineID)
    }
}
