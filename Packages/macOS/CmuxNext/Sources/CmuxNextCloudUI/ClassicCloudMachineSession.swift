import CmuxNextAgentPane
import CmuxNextDaemon
public import CmuxNextDaemonService
import CmuxNextRemote
import CmuxNextWakeups
public import Foundation
public import Observation

/// A classic Cloud VM exposed as a first-class NEXT remote machine. The VM id
/// remains the machine id. The compatibility link owns only the local tunnel
/// and daemon carrier, so the classic provider remains the lifecycle owner.
@MainActor
@Observable
public final class ClassicCloudMachineSession {
    public let machineID: String
    public var name: String
    public let daemon: DaemonService
    @ObservationIgnored private let vms: CloudClassicVMs
    @ObservationIgnored private let link: ClassicCloudMachineLink
    @ObservationIgnored private let deviceFingerprint: @Sendable () async throws -> String
    @ObservationIgnored private let deviceName: String
    public private(set) var status: String = "offline"
    @ObservationIgnored private var opening: Task<DaemonService, any Error>?
    @ObservationIgnored private var closed = false

    public init(vm: CloudClassicVMs.VM, vms: CloudClassicVMs, binary: URL, pathsRoot: URL, daemon: DaemonService,
         deviceFingerprint: @escaping @Sendable () async throws -> String, deviceName: String) {
        machineID = vm.id
        name = vm.name
        self.vms = vms
        self.deviceFingerprint = deviceFingerprint
        self.deviceName = deviceName
        self.daemon = daemon
        link = ClassicCloudMachineLink.make(machineID: vm.id, binary: binary, pathsRoot: pathsRoot)
    }

    public func update(_ vm: CloudClassicVMs.VM) { name = vm.name }

    /// All concurrent clicks share one wake, tunnel enrollment and daemon handshake.
    public func open() async throws -> DaemonService {
        guard !closed else { throw CancellationError() }
        if let opening { return try await opening.value }
        status = "connecting"
        // task-owner: the session; removing its account or VM cancels the in-flight open.
        let task = Task {
            defer { opening = nil }
            do {
                let prior = daemon.store.connectionState
                if !daemon.isLive { try await establish() }
                try await waitUntilReady(prior: prior)
                try Task.checkCancellation()
                status = "connected"
                return daemon
            } catch {
                guard !Task.isCancelled else { throw CancellationError() }
                status = "failed"
                daemon.shutdownConnection()
                throw error
            }
        }
        opening = task
        return try await task.value
    }

    private func establish() async throws {
        try Task.checkCancellation()
        guard let vm = try await vms.list().first(where: { $0.id == machineID }) else {
            throw AgentPaneCloudMachines.ClassicRefusal(code: "cloud.classic.failed", message:
                String(localized: "cloud.classic.unavailable", defaultValue: "This machine is no longer available.", table: "Cloud", bundle: .localizedModule))
        }
        try Task.checkCancellation()
        if vm.stage == "paused" { try await vms.resume(machineID) }
        let deviceID = try await deviceFingerprint()
        let wireguard = ClassicCloudWireGuardIdentity()
        let fingerprint = wireguard.fingerprint(deviceID: deviceID, machineID: machineID)
        try Task.checkCancellation()
        let attach = try await vms.attach(machineID, deviceFingerprint: fingerprint)
        try Task.checkCancellation()
        let enrolled = try await vms.enroll(publicKey: wireguard.publicKey, deviceID: deviceID,
                                            deviceFingerprint: fingerprint, deviceName: deviceName)
        try Task.checkCancellation()
        let link = link
        let configuration = try await wireguard.config(byFilling: enrolled)
        await link.configure(.init(route: attach.route, wireguardConfig: configuration))
        try Task.checkCancellation()
        daemon.shutdownConnection()
        daemon.start(remote: { try await link.socketPath() }, requiredCapabilities: [], followsLink: true)
    }

    /// A socket alone can precede the machine's first workspace list. Bound both waits together.
    private func waitUntilReady(prior: DaemonConnectionState) async throws {
        let daemon = daemon
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await daemon.waitForReadySnapshot() }
            group.addTask {
                await ObservationDeadline(owner: "classic-cloud.open").until({
                    if case .failed = daemon.store.connectionState { return daemon.store.connectionState != prior }
                    return false
                }, limit: .seconds(90))
                try Task.checkCancellation()
                throw AgentPaneCloudMachines.ClassicRefusal(code: "cloud.classic.failed", message:
                    String(localized: "cloud.classic.connectFailed", defaultValue: "Couldn’t connect to this machine.", table: "Cloud", bundle: .localizedModule))
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }

    public func close() {
        closed = true
        opening?.cancel()
        status = "offline"
        daemon.shutdownConnection()
        let link = link
        // task-owner: one short link teardown task after removal from the registry.
        Task { await link.disconnect() }
    }
}
