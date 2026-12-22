public import CmuxNextAgentPane
public import CmuxNextCloud
public import CmuxNextDaemon
public import CmuxNextDaemonService
public import CmuxNextWakeups
public import Foundation

/// Shared classic-VM wiring used by the App composition root. Keeping the lifecycle and action plumbing here keeps
/// the App target focused on injecting platform services.
@MainActor
public struct CloudClassicAppWiring {
    public init() {}
    public static func sessionFactory(
        vms: CloudClassicVMs, binary: URL?, pathsRoot: URL,
        deviceFingerprint: @escaping @Sendable () async throws -> String, deviceName: String,
        makeDaemon: @escaping (CloudClassicVMs.VM) -> DaemonService,
        existing: @escaping (String) -> ClassicCloudMachineSession?, add: @escaping (ClassicCloudMachineSession) -> Void
    ) -> (CloudClassicVMs.VM) -> ClassicCloudMachineSession? {
        { vm in
            guard let binary else { return nil }
            if let session = existing(vm.id) { session.update(vm); return session }
            let session = ClassicCloudMachineSession(vm: vm, vms: vms, binary: binary, pathsRoot: pathsRoot,
                                                     daemon: makeDaemon(vm), deviceFingerprint: deviceFingerprint, deviceName: deviceName)
            add(session)
            return session
        }
    }

    public static func actions(
        vms: CloudClassicVMs, session: @escaping (CloudClassicVMs.VM) -> ClassicCloudMachineSession?, op: @escaping CloudAppOp,
        confirm: @escaping (String, String, String) async -> Bool,
        createWorkspace: @escaping (DaemonService) async throws -> Void
    ) -> CloudClassicActions {
        CloudClassicActions(vms: { vms }, op: op, confirm: confirm, open: { id in
            let vm = try await vms.list().first { $0.id == id }
            guard let vm, let machine = session(vm) else {
                throw AgentPaneCloudMachines.ClassicRefusal(code: "cloud.classic.failed", message: "This classic machine cannot be opened in this build.")
            }
            machine.connect()
            await ObservationDeadline(owner: "classic-cloud.open").until({ machine.daemon.connection != nil }, limit: .seconds(90))
            guard machine.daemon.connection != nil else {
                throw AgentPaneCloudMachines.ClassicRefusal(code: "cloud.classic.failed", message: "The classic machine did not connect in time.")
            }
            do { try await createWorkspace(machine.daemon) }
            catch { throw AgentPaneCloudMachines.ClassicRefusal(code: "cloud.classic.failed", message: error.localizedDescription) }
        })
    }
}
