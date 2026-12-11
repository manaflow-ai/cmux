public import CmuxNextActions
public import CmuxNextBridge
public import CmuxNextCloud
public import CmuxNextCompat
public import CmuxNextDaemon
public import CmuxNextWakeups
public import Foundation
public import Observation
import os

/// The Cloud machines of Cloud Spaces, one per workspace that booted one (S20-S26), and their life:
///
/// - New Workspace in a Cloud Space boots a new machine from the Space's environment (``boot(environment:label:workspace:name:)``),
///   records the workspace as its owner in the home daemon's personal state (`set-workspace-machine claim`), sets its idle
///   pause and connects its daemon.
/// - The owning workspace's close or archive pauses the machine; its reopen resumes it; its delete asks, then deletes it.
///   A pane of the machine in another workspace never moves its life (only `owner` does).
/// - The status comes from `cloud.machine.watch` events of the Cloud app server, which the home daemon feeds from each
///   watched machine's pushed state (`apps-machine-state-watch`). No timer, no polling.
/// - At launch the owned machines come back from the personal state; a paused one stays paused.
/// - Never This Mac in a machine's place: every failure is refused with the service's own reason.
@MainActor @Observable
public final class CloudSpaceMachines {
    /// What the app gives: the ops, the person-confirmed ops, the home daemon and the account facts.
    public struct Host {
        public var op: CloudAppOp
        /// A user-only op (boot, delete) after the person confirms (`confirm`).
        public var userOp: @MainActor (_ op: String, _ args: JSONValue, _ confirm: @escaping @MainActor () async -> Bool) async throws -> JSONValue
        public var local: DaemonService
        public var mainWork: MainWorkScheduler
        /// The platform origin and the Cloud team the home daemon watches machines with; nil when signed out.
        public var watchScope: @MainActor () -> (platform: String, team: String?)?

        public init(op: @escaping CloudAppOp,
                    userOp: @escaping @MainActor (String, JSONValue, @escaping @MainActor () async -> Bool) async throws -> JSONValue,
                    local: DaemonService, mainWork: MainWorkScheduler,
                    watchScope: @escaping @MainActor () -> (platform: String, team: String?)?) {
            self.op = op
            self.userOp = userOp
            self.local = local
            self.mainWork = mainWork
            self.watchScope = watchScope
        }
    }

    public private(set) var machines = KeyedList<CloudSpaceMachine>()
    public let hub: CloudCarrierHub
    @ObservationIgnored private var onRemoved: (@MainActor (CloudSpaceMachine) -> Void)?
    /// `cloud.spaceIdlePauseMinutes`: the idle pause each new machine gets.
    @ObservationIgnored public var idleMinutes: @MainActor () -> Int = { 30 }
    /// `cloud.defaultMachineSize` as a shape; nil for `auto` (``standardSize``).
    @ObservationIgnored public var machineSize: @MainActor () -> (cpu: Int, memoryMb: Int, diskMb: Int)? = { nil }
    /// The standard start shape (2 vCPU, 4 GB, 20 GB) of `auto`.
    public static let standardSize = (cpu: 2, memoryMb: 4096, diskMb: 20480)
    /// Where the owning workspace is now, read inside an observation (the app's tree and sidebar document).
    @ObservationIgnored public var ownerState: @MainActor (_ workspace: String, _ daemon: DaemonService) -> CloudSpaceOwnerState = { _, _ in .unknown }
    @ObservationIgnored private let host: Host
    @ObservationIgnored private var records: [String: JSONValue] = [:]
    @ObservationIgnored private var started = false
    @ObservationIgnored private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "cloud.space")

    public init(host: Host, hub: CloudCarrierHub) {
        self.host = host
        self.hub = hub
    }

    public func machine(_ machineID: String) -> CloudSpaceMachine? { machines[key: machineID] }

    /// The machine `workspace` booted, if any.
    public func owned(by workspace: String) -> CloudSpaceMachine? { machines.first { $0.owner == workspace } }

    /// Starts following the home daemon: its `cloud.machine.watch` events, and its personal state's owned machines.
    /// `removed`: a machine left (deleted); the registry closes the connections that live outside it.
    public func start(removed: @escaping @MainActor (CloudSpaceMachine) -> Void) {
        guard !started else { return }
        started = true
        onRemoved = removed
        host.local.store.sideEvents.subscribe { [weak self] event in
            guard let event = AppServerEvent(event), event.name == "cmux.cloud.machine.watch" else { return }
            self?.apply(event.payload["data"] ?? .null)
        }
        // task-owner: lives as long as the app; each change of the personal state's machines restores the new ones.
        Task { [weak self] in
            for await owned in ObservationStream({ [weak self] in self?.host.local.store.personal.workspaceMachines ?? [:] }) {
                self?.restore(owned)
            }
        }
    }

    /// Boots a new machine for workspace `workspace` from `environment` and connects it. Throws the service's reason
    /// (a full plan, no credit, a refused environment); never falls back to This Mac.
    public func boot(environment: String, label: String, workspace: String, name: String) async throws -> CloudSpaceMachine {
        guard let connection = host.local.connection, await connection.supportsWorkspaceMachines else {
            throw CloudSpaceRefusal(CloudStrings.spaceNeedsDaemonUpdate)
        }
        // `cloud.defaultMachineSize`; `auto` is the standard start shape. A size above the plan is the service's refusal.
        let size = machineSize() ?? Self.standardSize
        let args: JSONValue = .object(["environment": .string(environment), "name": .string(name), "size": .object([
            "cpu": .number(Double(size.cpu)), "memory_mb": .number(Double(size.memoryMb)), "disk_mb": .number(Double(size.diskMb)),
        ])])
        // The person's own New Workspace in a Space whose computer they set to cmux Cloud is the confirmation.
        let answer = try await host.userOp("cloud.environment.boot", args, { true })
        guard let record = answer["machine"], let id = record["id"]?.stringValue, !id.isEmpty else {
            throw CloudLinkError.invalidAnswer("cloud.environment.boot answered no machine")
        }
        let machine = add(id, owner: workspace, environment: environment, label: label, record: record)
        do {
            try await connection.setWorkspaceMachine(workspace, step: .claim, machine: id, environment: environment)
        } catch {
            machine.problem = Self.reason(error)
            logger.error("claim of \(id, privacy: .public) failed: \(String(describing: error), privacy: .public)")
        }
        await setIdlePause(id)
        await connect(machine)
        return machine
    }

    /// New Workspace in a Cloud Space as one tracked work: boots the machine, waits for its daemon, then `create`s the
    /// workspace there. `ended` runs before `create` and on a failure (the stand-in row goes); a failure is the
    /// service's reason, never This Mac.
    public func open(environment: String, label: String, workspace: String, name: String, ended: @escaping @MainActor () -> Void,
                     create: @escaping @MainActor (DaemonService) async throws -> Void) -> ActionWork {
        // task-owner: the action registry tracks it; each step is bounded by the service's answers.
        Task {
            do {
                let daemon = try await ready(try await boot(environment: environment, label: label, workspace: workspace, name: name))
                ended()
                try await create(daemon)
                return nil
            } catch {
                ended()
                return ActionWorkFailure(Self.reason(error))
            }
        }
    }

    /// Deletes `machine` as one tracked work once the person confirms; `deleted` runs after the delete.
    public func deleteWork(_ machine: CloudSpaceMachine, confirm: @escaping @MainActor () async -> Bool,
                           deleted: @escaping @MainActor () -> Void) -> ActionWork {
        // task-owner: the action registry tracks it.
        Task {
            guard await delete(machine, confirm: confirm) else { return machine.problem.map { ActionWorkFailure($0) } }
            deleted()
            return nil
        }
    }

    /// Waits until `machine`'s daemon is connected, then records it running. Throws when its link fails or it was deleted.
    public func ready(_ machine: CloudSpaceMachine) async throws -> DaemonService {
        for await state in ObservationStream({ machine.daemon.store.connectionState }) {
            switch state {
            case .connected(let identity):
                if let session = identity.sessionID {
                    await recordStep(machine, .running, session: session)
                }
                return machine.daemon
            case .failed(let message):
                throw CloudSpaceRefusal(message)
            case .connecting, .disconnected:
                guard machines.contains(key: machine.machineID) else { throw CancellationError() }
            }
        }
        throw CancellationError()
    }

    /// The owning workspace closed or was archived: the machine pauses (a guest pane's workspace never calls this).
    public func pause(_ machine: CloudSpaceMachine) async {
        guard machine.status != "paused", machine.status != "pausing" else { return }
        let before = machine.status
        machine.status = "pausing"
        do {
            _ = try await host.op("cloud.machine.pause", Self.args(machine.machineID), UUID().uuidString, .script)
            await recordStep(machine, .pause)
            machine.disconnect()
            await hub.park(machine.machineID)
            machine.status = "paused"
            machine.problem = nil
        } catch {
            machine.status = before
            machine.problem = Self.reason(error)
        }
    }

    /// The owning workspace reopened: the machine resumes and its daemon connects again.
    public func resume(_ machine: CloudSpaceMachine) async {
        do {
            await recordStep(machine, .resume)
            _ = try await host.op("cloud.machine.start", Self.args(machine.machineID), UUID().uuidString, .script)
            machine.status = "starting"
            machine.problem = nil
            await connect(machine)
            _ = try await ready(machine)
        } catch {
            machine.problem = Self.reason(error)
        }
    }

    /// Deletes `machine` once the person confirms (`confirm`); false when they kept it or the delete failed.
    public func delete(_ machine: CloudSpaceMachine, confirm: @escaping @MainActor () async -> Bool) async -> Bool {
        do {
            _ = try await host.userOp("cloud.machine.delete", Self.args(machine.machineID), confirm)
        } catch is CancellationError {
            return false
        } catch {
            machine.problem = Self.reason(error)
            return false
        }
        await recordStep(machine, .delete)
        remove(machine)
        return true
    }

    /// The person opened workspace `workspace`: its paused machine resumes (attach resumes, S20-S26).
    public func attached(_ workspace: String) {
        guard let machine = owned(by: workspace), !machine.isDialable, machine.status != "deleting", machine.status != "destroyed" else { return }
        // task-owner: one resume, bounded by the service's answers.
        Task { await resume(machine) }
    }

    /// The account ended: every machine's link ends (the machines keep running or pausing on their own).
    public func accountEnded() async {
        for machine in machines { machine.disconnect() }
        await hub.accountEnded()
    }

    private func add(_ id: String, owner: String, environment: String, label: String, record: JSONValue) -> CloudSpaceMachine {
        if let known = machines[key: id] { return known }
        let machine = CloudSpaceMachine(machineID: id, owner: owner, environment: environment, label: label,
                                        status: record["status"]?.stringValue ?? "starting", mainWork: host.mainWork)
        _ = machines.append(machine, key: id)
        records[id] = record
        follow(machine)
        return machine
    }

    /// Moves `machine`'s life with its owning workspace: shown -> archived or closed pauses it, archived -> shown
    /// resumes it. A first read (launch, a boot whose workspace is not made yet) moves nothing.
    private func follow(_ machine: CloudSpaceMachine) {
        let owner = machine.owner, daemon = machine.daemon, id = machine.machineID
        // task-owner: ends at the first change after the machine left the list.
        Task { [weak self] in
            var last: CloudSpaceOwnerState?
            for await state in ObservationStream({ [weak self] () -> CloudSpaceOwnerState in self?.ownerState(owner, daemon) ?? .unknown }) {
                guard let self, let machine = machines[key: id] else { return }
                defer { if state != .unknown { last = state } }
                switch (last, state) {
                case (.shown?, .archived), (.shown?, .closed): await pause(machine)
                case (.archived?, .shown): await resume(machine)
                default: break
                }
            }
        }
    }

    private func remove(_ machine: CloudSpaceMachine) {
        machine.disconnect()
        machine.status = "destroyed"
        _ = machines.remove(key: machine.machineID)
        records[machine.machineID] = nil
        Task { await hub.stop(machine.machineID) }
        onRemoved?(machine)
        watchList()
    }

    private func connect(_ machine: CloudSpaceMachine) async {
        await hub.allow(machine.machineID)
        // The home daemon sends app server events only to a connection that sent an `apps-` request.
        _ = try? await host.local.connection?.request(AppsTerminalLinksRequest())
        watchList()
        machine.connect(op: host.op, local: { [weak self] in self?.host.local.identity })
    }

    /// The owned machines of the personal state that this app does not show yet; a running one connects.
    private func restore(_ owned: [String: WorkspaceMachineRecord]) {
        for record in owned.values where record.state != .deleted && !machines.contains(key: record.machine) {
            let status = record.state == .paused ? "paused" : "starting"
            let machine = add(record.machine, owner: record.workspaceKey, environment: record.environment, label: record.environment,
                              record: .object(["id": .string(record.machine), "status": .string(status)]))
            guard record.state != .paused else { continue }
            // task-owner: one connect per restored machine; a machine that was still starting is recorded running.
            Task {
                await connect(machine)
                _ = try? await ready(machine)
            }
        }
        if !owned.isEmpty { watchList() }
    }

    private func setIdlePause(_ id: String) async {
        let seconds = max(1, idleMinutes()) * 60
        do {
            _ = try await host.op("cloud.machine.idle_policy.set",
                                  .object(["machine": .string(id), "idle_seconds": .number(Double(seconds))]), UUID().uuidString, .script)
        } catch {
            logger.error("idle pause of \(id, privacy: .public) not set: \(String(describing: error), privacy: .public)")
        }
    }

    /// Names the owned machines to the home daemon, which holds their state sockets and feeds `cloud.machine.watch`.
    private func watchList() {
        guard let scope = host.watchScope(), let connection = host.local.connection else { return }
        let list = JSONValue.array(machines.compactMap { records[$0.machineID] })
        // task-owner: one request; a newer list replaces it.
        Task { _ = try? await connection.request(AppsMachineStateWatchRequest(machines: list, platform: scope.platform, team: scope.team)) }
    }

    /// One `cloud.machine.watch` event: `{type: upsert, machine}` or `{type: removed, id}`.
    private func apply(_ event: JSONValue) {
        if event["type"]?.stringValue == "removed", let id = event["id"]?.stringValue {
            machines[key: id]?.status = "destroyed"
            return
        }
        guard let record = event["machine"], let id = record["id"]?.stringValue, let machine = machines[key: id],
              let status = record["status"]?.stringValue else { return }
        records[id] = record
        let wasDialable = machine.isDialable, before = machine.status
        machine.status = status
        // Paused elsewhere (the idle pause, the CLI): no retry dials it awake, and the record follows. Started elsewhere:
        // it connects.
        if wasDialable, !machine.isDialable { machine.disconnect() }
        if status == "paused", before != "paused" { Task { await recordStep(machine, .pause) } }
        if !wasDialable, machine.isDialable { Task { await connect(machine) } }
    }

    /// Records one life step of `machine` in the home daemon's personal state. The daemon refuses a step that does not
    /// follow (a machine the idle pause paused is already `paused`); the machine's real state is the service's, so a
    /// refusal is logged, never shown.
    private func recordStep(_ machine: CloudSpaceMachine, _ step: WorkspaceMachineStep, session: String? = nil) async {
        do {
            try await host.local.connection?.setWorkspaceMachine(machine.owner, step: step, sessionID: session)
        } catch {
            logger.notice("record \(String(describing: step), privacy: .public) of \(machine.machineID, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }

    private static func args(_ machine: String) -> JSONValue { .object(["machine": .string(machine)]) }

    /// The service's own words for `error`.
    nonisolated public static func reason(_ error: any Error) -> String {
        if let failure = error as? CloudAppOpFailure, !failure.message.isEmpty { return failure.message }
        if let refusal = error as? CloudSpaceRefusal { return refusal.message }
        return error.localizedDescription
    }
}

/// Where a Cloud machine's owning workspace is (``CloudSpaceMachines/ownerState``).
public enum CloudSpaceOwnerState: Sendable, Equatable {
    /// Not known yet (its machine's tree has not listed it).
    case unknown
    case shown
    case archived
    /// Its machine's connected tree no longer lists it.
    case closed
}

extension CloudSpaceOwnerState {
    /// Where workspace `key` is: closed once `daemon`'s connected tree no longer lists it, archived while `doc` archives
    /// its row, else shown; unknown while a tree that is not connected does not list it.
    public init(_ key: String, on daemon: DaemonService, doc: SidebarDocument) {
        guard daemon.store.workspace(id: key) != nil else {
            if case .connected = daemon.store.connectionState {
                self = .closed
            } else {
                self = .unknown
            }
            return
        }
        self = doc.isArchived(workspace: key) ? .archived : .shown
    }
}

/// A Cloud Space's refusal in the app's own words.
public struct CloudSpaceRefusal: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}
