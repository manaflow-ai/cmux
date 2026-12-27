import CmuxNextActions
import CmuxNextDaemon
public import CmuxNextDaemonService
import CmuxNextRemoteView
public import CmuxNextRemoteLocalhostService
/// Set Workspace Localhost (`ActionRegistry.setWorkspaceLocalhost`): the App resolves the
/// workspace and shows the approval card.
enum RemoteLocalhostHandlers {
    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        let services = context.services
        registry.bind("workspace.setRemoteLocalhost", requires: DaemonCapability.personalRemoteLocalhost.rawValue,
                      daemon: services.machines.local, run: { invocation in
            try services.registry.setWorkspaceLocalhost(invocation, workspace: {
                let (model, _) = try context.workspace(invocation); return (model.id, model.displayName)
            }, machines: services.machines, refusals: (RefusalStrings.unknownLocalhostChoice, RefusalStrings.noWorkspaceToActOn, RefusalStrings.localhostChoiceNotApproved)) { workspace, choice in
                await UserOnlySettingConfirmation.ask(UserOnlySettingConfirmation.spec(ConfirmationStrings.remoteLocalhostTitle, ConfirmationStrings.remoteLocalhostBody(workspace, choice)), reason: ConfirmationStrings.remoteLocalhostReason, services)
            }
        })
    }
}
extension DaemonService: RemoteLocalhostDaemon {}
extension MachineRegistry: RemoteLocalhostMachines {
    /// The remote localhost service of these machines (`AppServices.remoteLocalhost`).
    func makeRemoteLocalhost() -> RemoteLocalhostService { RemoteLocalhostService(machines: self) }
    var localRemoteDaemon: any RemoteLocalhostDaemon { local }
    var allLocalhostDaemons: [any RemoteLocalhostDaemon] { daemons }
    func remoteDaemon(forTab tab: TabModel) -> any RemoteLocalhostDaemon { daemon(forTab: tab) }
    func remoteDaemon(machine machineID: String) -> (any RemoteLocalhostDaemon)? { daemon(machine: machineID) }
    func personalAddress(ofWorkspace id: String) -> (session: String, key: String)? { WindowProfiles.qualified(id, machines: self).map { ($0.session, $0.key) } }
    func cloudMachineBadge(machine machineID: String) -> String? { nil }
    func isSSHMachine(_ machineID: String) -> Bool { sshSession(machineID) != nil }
    func cloudMachineConnectionTarget(machine machineID: String, requiresConfirmation: Bool = true) -> RemoteConnectionTarget? { nil }
}
