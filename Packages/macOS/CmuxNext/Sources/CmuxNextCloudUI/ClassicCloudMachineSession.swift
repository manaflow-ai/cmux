import CmuxNextAgentPane
import CmuxNextDaemon
public import CmuxNextDaemonService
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
    /// This app's cmux-tui, which holds the link.
    @ObservationIgnored let binary: URL
    public private(set) var status: String = "offline"
    /// The composer's stage of Classic's own status word at the last list read (`ready`, `paused`, `creating`…).
    public private(set) var stage: String
    /// The machine as Classic last listed it: its menu's verbs, address and size.
    public private(set) var details: ClassicCloudMachineDetails
    /// Its ports and gauges, for the pane's tabs.
    public let inspection: ClassicCloudMachineInspection
    @ObservationIgnored private var opening: Task<DaemonService, any Error>?
    @ObservationIgnored private var closed = false
    /// Whether the open in flight may wake a paused machine: true once a person asked for it.
    @ObservationIgnored private var wakes = false
    /// The machine sleeps, and nobody asked to wake it.
    private struct Asleep: Error {}

    public init(vm: CloudClassicVMs.VM, vms: CloudClassicVMs, binary: URL, pathsRoot: URL, daemon: DaemonService,
         deviceFingerprint: @escaping @Sendable () async throws -> String, deviceName: String) {
        machineID = vm.id
        name = vm.name
        stage = vm.stage
        details = vm.details
        (self.vms, self.binary) = (vms, binary)
        self.deviceFingerprint = deviceFingerprint
        self.deviceName = deviceName
        self.daemon = daemon
        link = ClassicCloudMachineLink.make(machineID: vm.id, binary: binary, pathsRoot: pathsRoot)
        inspection = ClassicCloudMachineInspection(machineID: vm.id, vms: vms, daemon: daemon, link: link)
    }

    public func update(_ vm: CloudClassicVMs.VM) {
        if name != vm.name { name = vm.name }
        if stage != vm.stage { stage = vm.stage }
        // The answer of a create or a rename carries no details: those stay as listed.
        if vm.details != details, vm.details != .init() { details = vm.details }
    }

    /// What the pane's row says: this Mac's link first, else Classic's own word.
    public var state: State {
        if status == "connecting" { return .connecting }
        if daemon.isLive { return .connected }
        if status == "failed" { return .unreachable }
        switch stage {
        case "paused": return .paused
        case "creating", "resuming": return .starting
        case "failed": return .failed
        default: return .ready
        }
    }

    /// The sidebar header's word: this Mac's link, else Classic's own state of a machine it has not connected to.
    public var headerStatus: String {
        guard status == "offline" else { return status }
        return switch stage {
        case "paused", "failed": stage
        case "creating", "resuming": "connecting"
        default: "ready"
        }
    }

    public nonisolated enum State: Sendable, Equatable { case connected, connecting, ready, paused, starting, failed, unreachable }

    /// Ends this Mac's link and keeps the machine listed (it was paused); the next open connects again.
    func disconnect(stage: String) {
        opening?.cancel()
        status = "offline"
        self.stage = stage
        inspection.forget()
        daemon.shutdownConnection()
        let link = link
        // task-owner: one short link teardown after a pause.
        Task { await link.disconnect() }
    }

    /// Refresh tries a machine again that could not be reached.
    func forgetFailure() { if opening == nil, status == "failed" { status = "offline" } }

    /// Connects a machine that runs, for the pane to list what it holds, as classic did. It never wakes a paused one.
    func connectIfRunning() async {
        guard status == "offline", state == .ready else { return }
        do { _ = try await open(wakes: false) } catch {} // the row says why
    }

    /// All concurrent clicks share one wake, tunnel enrollment and daemon handshake.
    public func open() async throws -> DaemonService { try await open(wakes: true) }

    private func open(wakes asked: Bool) async throws -> DaemonService {
        guard !closed else { throw CancellationError() }
        wakes = asked || (opening != nil && wakes)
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
                stage = "ready"
                return daemon
            } catch is Asleep {
                guard !Task.isCancelled else { throw CancellationError() }
                (status, stage) = ("offline", "paused")
                throw Asleep()
            } catch {
                guard !Task.isCancelled else { throw CancellationError() }
                status = "failed"
                daemon.logger.error("classic machine not reached: \(String(describing: error), privacy: .private)")
                daemon.shutdownConnection()
                throw error
            }
        }
        opening = task
        return try await task.value
    }

    private func establish() async throws {
        try Task.checkCancellation()
        guard let vm = try await vms.list().machines.first(where: { $0.id == machineID }) else {
            throw AgentPaneCloudMachines.ClassicRefusal(code: "cloud.classic.failed", message:
                ClassicCloudStrings.gone)
        }
        try Task.checkCancellation()
        if vm.stage == "paused" {
            guard wakes else { throw Asleep() }
            try await vms.resume(machineID)
        }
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
                    ClassicCloudStrings.unreachableDetail)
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
