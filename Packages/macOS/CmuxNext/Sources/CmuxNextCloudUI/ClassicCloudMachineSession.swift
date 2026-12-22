import CmuxNextCloud
import CmuxNextCloudUI
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextRemote
import CmuxNextWorkspaceRepair
import CmuxNextWakeups
import Foundation
import Observation

/// A classic Cloud VM exposed as a first-class NEXT remote machine. The VM id
/// remains the machine id. The compatibility link owns only the local tunnel
/// and daemon carrier, so the classic provider remains the lifecycle owner.
@MainActor
@Observable
public final class ClassicCloudMachineSession {
    let machineID: String
    var name: String
    let daemon: DaemonService
    @ObservationIgnored let emptyWorkspaces: EmptyWorkspaceRepair
    @ObservationIgnored private let vms: CloudClassicVMs
    @ObservationIgnored private let link: ClassicCloudMachineLink
    @ObservationIgnored private let deviceFingerprint: @Sendable () async throws -> String
    @ObservationIgnored private let deviceName: String
    private(set) var status: String = "offline"
    var autoConnect = true

    public init(vm: CloudClassicVMs.VM, vms: CloudClassicVMs, binary: URL, paths: CloudPaths,
         deviceFingerprint: @escaping @Sendable () async throws -> String, deviceName: String,
         mainWork: MainWorkScheduler) {
        machineID = vm.id
        name = vm.name
        self.vms = vms
        self.deviceFingerprint = deviceFingerprint
        self.deviceName = deviceName
        daemon = DaemonService(machineID: vm.id, echoesPlacementShift: true, mainWork: mainWork)
        emptyWorkspaces = EmptyWorkspaceRepair(daemon: daemon)
        link = ClassicCloudMachineLink.make(machineID: vm.id, binary: binary, pathsRoot: paths.root)
    }

    public func update(_ vm: CloudClassicVMs.VM) { name = vm.name }

    public func connect() {
        autoConnect = true
        status = "connecting"
        let vmID = machineID
        let vms = vms, link = link, daemon = daemon, fingerprint = deviceFingerprint, deviceName = deviceName
        // task-owner: one reconnect task per session; it ends when attach/enroll and daemon startup finish.
        Task { [weak self] in
            do {
                let fingerprint = try await fingerprint()
                let attach = try await vms.attach(vmID, deviceFingerprint: fingerprint)
                let wireguard = ClassicCloudWireGuardIdentity()
                let enrolled = try await vms.enroll(publicKey: wireguard.publicKey, deviceID: fingerprint,
                                                    deviceFingerprint: fingerprint, deviceName: deviceName)
                await link.configure(.init(route: attach.route, wireguardConfig: wireguard.config(byFilling: enrolled)))
                daemon.start(remote: { try await link.socketPath() }, requiredCapabilities: [], followsLink: true)
                self?.status = "connecting"
            } catch {
                self?.status = "failed"
                daemon.store.markFailed(String(describing: error))
            }
        }
    }

    public func disconnect() {
        autoConnect = false
        status = "offline"
        daemon.shutdownConnection()
        let link = link
        // task-owner: one short link teardown task; no retained state survives disconnect.
        Task { await link.disconnect() }
    }

    public func close() { disconnect() }

}
