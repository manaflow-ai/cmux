public import CmuxNextActions
import CmuxNextCompat
public import CmuxNextDaemon
public import CmuxNextWakeups
public import Foundation
public import Observation

/// Where a Space runs its workspaces: this Mac, a connected remote daemon, or a remote host
/// still connecting / offline (never silently falling back to this Mac).
public enum SpaceComputerResolution: Sendable {
    case local(DaemonService)
    case remote(DaemonService)
    case connecting(label: String, machineID: String?)
    /// A cmux Cloud Space (`defaults.computer`): each new workspace needs its own new machine from `environment`.
    /// No daemon until that machine is up, so New Workspace never lands on this Mac.
    case cloud(environment: String, label: String?)

    public var daemon: DaemonService? {
        switch self {
        case .local(let daemon), .remote(let daemon): daemon
        case .connecting, .cloud: nil
        }
    }

    /// The app machine id of the remote computer; nil on this Mac and for a host whose id is not known yet.
    public var remoteMachineID: String? {
        switch self {
        case .local: nil
        case .remote(let daemon): daemon.machineID
        case .connecting(_, let machineID): machineID
        case .cloud: nil
        }
    }

    public var isRemote: Bool {
        switch self {
        case .local: false
        case .remote, .connecting, .cloud: true
        }
    }
}

/// Coordinates Remote Spaces: binds a Space (`ProfileID`) to a remote computer (`default_session_id`
/// + `set-profile-follows`), resolves which daemon a Space targets, keeps pending bindings while a
/// new SSH host connects, and brings a waiting Remote Space online when its host connects.
@Observable @MainActor
public final class RemoteSpaceCoordinator {
    public struct PendingHost: Equatable, Sendable {
        public let machineID: String
        public let label: String
    }

    public struct ConnectedSSH: Sendable {
        public let machineID: String
        public let label: String
        public let daemon: DaemonService

        public init(machineID: String, label: String, daemon: DaemonService) {
            self.machineID = machineID
            self.label = label
            self.daemon = daemon
        }
    }

    public struct Host {
        public var localDaemon: @MainActor () -> DaemonService
        public var daemonForSession: @MainActor (String) -> DaemonService?
        public var daemonForMachine: @MainActor (String) -> DaemonService?
        public var machineName: @MainActor (String) -> String?
        public var machineIDForRecord: @MainActor (SessionRecord) -> String?
        public var connectSSH: @MainActor (String, Bool) throws -> ConnectedSSH
        public var reconnectMachine: @MainActor (String) -> Void
        /// How long a new workspace waits for machine `id`: a person's link deadline while it connects by itself (set to
        /// connect, not disconnected by the person, not waiting for one), nil when it does not.
        public var arrivalDeadline: @MainActor (String) -> Duration?
        public var closeTemporaryLocalWorkspace: @MainActor (String) -> Void
        /// Shows a space whose computer is up: `(space, daemon, window, makesWorkspace)`. `makesWorkspace` false when a
        /// waiting new workspace (``RemoteSpaceCoordinator/refusal(_:waits:onItsWay:offline:again:)``) owns the first one.
        public var onSpaceReady: @MainActor (ProfileID, DaemonService, String?, Bool) -> Void

        public init(localDaemon: @escaping @MainActor () -> DaemonService,
                    daemonForSession: @escaping @MainActor (String) -> DaemonService?,
                    daemonForMachine: @escaping @MainActor (String) -> DaemonService?,
                    machineName: @escaping @MainActor (String) -> String?,
                    machineIDForRecord: @escaping @MainActor (SessionRecord) -> String?,
                    connectSSH: @escaping @MainActor (String, Bool) throws -> ConnectedSSH,
                    reconnectMachine: @escaping @MainActor (String) -> Void,
                    arrivalDeadline: @escaping @MainActor (String) -> Duration?,
                    closeTemporaryLocalWorkspace: @escaping @MainActor (String) -> Void,
                    onSpaceReady: @escaping @MainActor (ProfileID, DaemonService, String?, Bool) -> Void) {
            self.localDaemon = localDaemon
            self.daemonForSession = daemonForSession
            self.daemonForMachine = daemonForMachine
            self.machineName = machineName
            self.machineIDForRecord = machineIDForRecord
            self.connectSSH = connectSSH
            self.reconnectMachine = reconnectMachine
            self.arrivalDeadline = arrivalDeadline
            self.closeTemporaryLocalWorkspace = closeTemporaryLocalWorkspace
            self.onSpaceReady = onSpaceReady
        }
    }

    private let host: Host
    /// Spaces bound to a remote host that has not persisted its `registry_id` yet.
    public private(set) var pending: [ProfileID: PendingHost] = [:]
    @ObservationIgnored private var bindTasks: [ProfileID: Task<Void, Never>] = [:]
    @ObservationIgnored private var waitTasks: [ProfileID: Task<Void, Never>] = [:]
    /// Spaces whose next ready belongs to a new workspace that waits for the host (``refusal``): that run makes the
    /// workspace, and the ready only shows the space, so one Cmd-N while the host connects makes exactly one.
    @ObservationIgnored private var retriesOwnReady: [ProfileID: Int] = [:]
    /// Each window's first workspace of a Space while its create runs on a remote computer (``firstWorkspaceCreate``): made
    /// while the window showed none of the Space (entering it, the host's ready, a new workspace there), and the create
    /// can sit out a link drop and land after the reconnect. A new workspace asked for meanwhile in that window takes it
    /// (``takeFirstWorkspace``), and the host's ready waits for it (``awaitFirstWorkspace``). `made` ends with its id, nil
    /// when its create failed.
    @ObservationIgnored private var firstWorkspaces: [FirstWorkspaceSlot: (made: Task<String?, Never>, run: UUID)] = [:]

    private struct FirstWorkspaceSlot: Hashable {
        let space: ProfileID
        let windowID: String
    }

    public init(host: Host) {
        self.host = host
    }

    /// The target computer of `space`. Never falls back to this Mac when `space` is bound to a
    /// remote computer that is still connecting or offline. A remote daemon counts only while live
    /// (``DaemonService/isLive``): its `connection` stays set while a dropped link redials, and a
    /// workspace started on it then failed "not connected to cmux-tui" while the machine read connecting.
    public func resolution(for space: ProfileID) -> SpaceComputerResolution {
        if let pending = pending[space] {
            if let daemon = host.daemonForMachine(pending.machineID), daemon.isLive {
                return .remote(daemon)
            }
            return .connecting(label: pending.label, machineID: pending.machineID)
        }
        let local = host.localDaemon()
        let store = local.store
        let localSession = store.registryID
        let sessionID = targetSessionID(for: space, store: store, localSession: localSession)
        // A session binding wins; a space without one runs on cmux Cloud when it names a Cloud environment.
        if sessionID == nil, let computer = store.profile(space)?.defaults?.computer {
            return .cloud(environment: computer.environment, label: computer.label)
        }
        guard let sessionID, sessionID != localSession else { return .local(local) }
        if let remote = host.daemonForSession(sessionID) {
            if remote.isLive { return .remote(remote) }
            let label = host.machineName(remote.machineID) ?? store.personal.session(sessionID)?.machineName ?? sessionID
            return .connecting(label: label, machineID: remote.machineID)
        }
        let record = store.personal.session(sessionID)
        let label = record?.machineName ?? record?.sessionName ?? sessionID
        let machineID = record.flatMap(host.machineIDForRecord)
        return .connecting(label: label, machineID: machineID)
    }

    /// The daemon `space` spawns on now; nil while its remote computer connects, after starting
    /// ``waitUntilReady(space:windowID:)`` so the space shows its workspaces once the host is up.
    public func daemonOrWait(for space: ProfileID, windowID: String?) -> DaemonService? {
        if let daemon = resolution(for: space).daemon { return daemon }
        waitUntilReady(space: space, windowID: windowID)
        return nil
    }

    /// ``daemonOrWait(for:windowID:)`` for a Space action that makes a workspace now (New Workspace in Space, New
    /// Window in Space): a Remote Space whose computer connects or is offline, or a Cloud Space (a new machine per
    /// workspace, which only New Workspace starts), throws `refusal`, so nothing starts on This Mac instead.
    public func spawnDaemon(for space: ProfileID, windowID: String?, refusal: @autoclosure () -> any Error) throws -> DaemonService {
        if case .cloud = resolution(for: space) { throw refusal() }
        guard let daemon = daemonOrWait(for: space, windowID: windowID) else { throw refusal() }
        return daemon
    }

    /// The name of `space`'s SSH host while it is on its way by itself (connecting, or redialing after its link
    /// dropped); nil for a host the person disconnected that nobody connected again, This Mac, a Cloud Space or a live one.
    public func hostOnItsWay(_ space: ProfileID) -> String? {
        guard case .connecting(let label, let machineID?) = resolution(for: space), host.arrivalDeadline(machineID) != nil else { return nil }
        return label
    }

    /// A refused new workspace (its computer not live) as tracked work. For `space`'s own host on its way
    /// (``hostOnItsWay(_:)``) and `waits`, it waits for the host (``Host/arrivalDeadline``, observation driven) and runs
    /// `again` in its place; else, or when the host does not come, it fails in the state's words: `onItsWay(name)` while
    /// the host connects, `offline` otherwise. `space` nil: the run named another machine, which it never waits for.
    public func refusal(_ space: ProfileID?, waits: Bool, onItsWay: @escaping @MainActor (String) -> String, offline: String,
                        again: @escaping @MainActor () -> Void) -> ActionWork {
        let deadline = space.flatMap { waits ? arrivalDeadline(of: $0) : nil }
        if let space, deadline != nil { retriesOwnReady[space, default: 0] += 1 }
        return Task { [weak self] in
            if let space, let deadline, await self?.arrives(space, within: deadline) == true { again(); return nil }
            if let space, deadline != nil { self?.releaseReady(space) } // the host did not come: its later ready makes the first one again
            return ActionWorkFailure(space.flatMap { self?.hostOnItsWay($0) }.map(onItsWay) ?? offline)
        }
    }

    /// Notifies ``Host/onSpaceReady``, which makes the first workspace unless waiting new workspaces own it (every
    /// one of them runs again on this same arrival).
    private func ready(_ space: ProfileID, _ daemon: DaemonService, _ windowID: String?) {
        host.onSpaceReady(space, daemon, windowID, retriesOwnReady.removeValue(forKey: space) == nil)
    }

    /// One waiting new workspace gave up (its host did not come in time).
    private func releaseReady(_ space: ProfileID) {
        guard let count = retriesOwnReady[space] else { return }
        retriesOwnReady[space] = count > 1 ? count - 1 : nil
    }

    /// Starts the first workspace of `space` in window `windowID` (`start` claims it and returns its create): the window
    /// entered the Space while it showed none, or its host came up for it. On a remote computer it is kept as that
    /// window's first workspace until the create ends: a link that drops under it holds it until the reconnect, and the
    /// window still shows nothing. While one is on its way there, a second is never started (the window left the Space
    /// and came back, or the host's ready came meanwhile).
    public func startFirstWorkspace(space: ProfileID, windowID: String, on daemon: DaemonService,
                                    start: () -> () async throws -> String) {
        guard firstWorkspaces[FirstWorkspaceSlot(space: space, windowID: windowID)] == nil else { return }
        let create = firstWorkspaceCreate(of: space, window: windowID, on: daemon, start())
        Task { _ = try? await create() } // task-owner: the create's own deadlines bound it; a failure releases the window's claim
    }

    /// `create`, a new workspace of `space` in window `window` (nil `space`: the window shows one of it already), kept
    /// from now until it ends as that window's first workspace of the Space when it runs on a remote computer
    /// (``firstWorkspaces``), unless one is on its way there already.
    public func firstWorkspaceCreate(of space: ProfileID?, window: String?, on daemon: DaemonService?,
                                     _ create: @escaping () async throws -> String) -> () async throws -> String {
        guard let space, let window, let daemon, !daemon.isLocal, firstWorkspaces[FirstWorkspaceSlot(space: space, windowID: window)] == nil else { return create }
        let slot = FirstWorkspaceSlot(space: space, windowID: window), run = UUID(), (ended, end) = AsyncStream<String?>.makeStream()
        firstWorkspaces[slot] = (Task { for await made in ended { return made }; return nil }, run) // task-owner: ends with the create
        return { [weak self] in
            var made: String?
            defer { end.yield(made); end.finish(); if self?.firstWorkspaces[slot]?.run == run { self?.firstWorkspaces[slot] = nil } }
            let id = try await create()
            made = id
            return id
        }
    }

    /// The host's ready while a first workspace of `space` is on its way to window `windowID`: `then` (a re-check that makes
    /// one if that create failed or did not land in the Space) runs once it ends. False when none is on its way.
    public func awaitFirstWorkspace(of space: ProfileID, window windowID: String, then: @escaping @MainActor () -> Void) -> Bool {
        guard let first = firstWorkspaces[FirstWorkspaceSlot(space: space, windowID: windowID)] else { return false }
        // task-owner: ends with that create (its own deadlines bound it).
        Task { _ = await first.made.value; then() }
        return true
    }

    /// A plain new workspace in window `windowID` while `space` shows none there and its first one is on its way: that one,
    /// never a second (one act, one workspace; R5-R7 in scripts/cmux-next/remote-space-ssh-live.py). Once it ends, while
    /// `stillShown()` (the window still shows the Space), it `show`s it, or runs `again` if it failed. Nil: none on its way.
    public func takeFirstWorkspace(of space: ProfileID, window windowID: String, stillShown: @escaping @MainActor () -> Bool,
                                   show: @escaping @MainActor (String) -> Void, again: @escaping @MainActor () -> Void) -> ActionWork? {
        guard let first = firstWorkspaces[FirstWorkspaceSlot(space: space, windowID: windowID)] else { return nil }
        return Task { () -> ActionWorkFailure? in
            let made = await first.made.value
            guard stillShown() else { return nil }
            if let made { show(made) } else { again() }
            return nil
        }
    }

    private func arrivalDeadline(of space: ProfileID) -> Duration? {
        guard case .connecting(_, let machineID?) = resolution(for: space) else { return nil }
        return host.arrivalDeadline(machineID)
    }

    /// Whether `space`'s daemon turns live within `deadline`, read now and on every change it observes.
    private func arrives(_ space: ProfileID, within deadline: Duration) async -> Bool {
        // main-hop-allow: an ObservationStream read of one resolution per change, cancelled at `deadline`.
        let found = Task { @MainActor [weak self] () -> Bool in
            for await live in ObservationStream({ self?.resolution(for: space).daemon != nil }) where live { return true }
            return false
        }
        let bound = DemandTimer(owner: "RemoteSpaceCoordinator.arrives")
        bound.schedule(after: deadline) { @MainActor in found.cancel() }
        let live = await found.value
        bound.cancel()
        return live
    }

    /// Friendly computer name of a Remote Space; nil for a Local Space (`This Mac`).
    public func computerLabel(for space: ProfileID) -> String? {
        switch resolution(for: space) {
        case .local: nil
        case .remote(let daemon): host.machineName(daemon.machineID) ?? daemon.identity?.session ?? daemon.machineID
        case .connecting(let label, _): label
        case .cloud(let environment, let label): label ?? environment
        }
    }

    /// Connects `destination` over SSH and binds `space` to that computer: once the remote daemon reports its
    /// session id, saves `default_session_id` and `follows` on this Mac's daemon, and only once its store mirrors
    /// them clears the in-memory binding and shows the space (``Host/onSpaceReady``, the one path to ready;
    /// `showsWhenReady` false for a computer change, which makes no workspace). `follows` gains the session and
    /// keeps the others, so a workspace the space shows stays in it. Until then `resolution(for:)` answers from
    /// the pending host, so a new workspace never lands on this Mac.
    public func bind(space: ProfileID, destination: String, windowID: String? = nil,
                     temporaryLocalWorkspace: String? = nil, offerInstall: Bool = true,
                     showsWhenReady: Bool = true) throws {
        forget(space: space)
        let connected = try host.connectSSH(destination, offerInstall)
        pending[space] = PendingHost(machineID: connected.machineID, label: connected.label)
        let daemon = connected.daemon, local = host.localDaemon()
        // task-owner: ends once the binding is saved and mirrored, or `forget` / the next `bind` cancels it.
        // A host that goes offline keeps it waiting: the binding is kept until the host connects.
        bindTasks[space] = Task { [weak self] in
            var sessionID: String?
            for await id in ObservationStream({ daemon.connection != nil ? daemon.store.registryID : nil }) {
                if Task.isCancelled { return }
                if let id { sessionID = id; break }
            }
            guard let sessionID, !Task.isCancelled else { return }
            local.send("update-profile") { connection in
                _ = try await connection.request(UpdateProfileRequest(profile: space, defaultSessionID: .set(sessionID)))
                let follows = try await connection.listPersonal().profiles.first(where: { $0.id == space })?.follows ?? []
                if !follows.contains(sessionID) {
                    _ = try await connection.request(SetProfileFollowsRequest(profile: space, sessionIDs: follows + [sessionID]))
                }
                try await connection.clearSpaceComputer(space)
            }
            for await saved in ObservationStream({
                local.store.profile(space)?.defaultSessionID == sessionID && (local.store.personal.follows[space] ?? []).contains(sessionID)
            }) {
                if Task.isCancelled { return }
                if saved { break }
            }
            guard let self, !Task.isCancelled else { return }
            self.pending[space] = nil
            self.bindTasks[space] = nil
            self.waitTasks.removeValue(forKey: space)?.cancel()
            if let temporaryLocalWorkspace { self.host.closeTemporaryLocalWorkspace(temporaryLocalWorkspace) }
            if showsWhenReady { self.ready(space, daemon, windowID) }
        }
    }

    /// Clears `space`'s remote binding so it targets This Mac again. `follows` is kept: the workspaces the
    /// space shows stay in it, on the computer they run on.
    public func unbindToLocal(space: ProfileID) {
        bindTasks[space]?.cancel()
        bindTasks[space] = nil
        waitTasks[space]?.cancel()
        waitTasks[space] = nil
        retriesOwnReady[space] = nil
        firstWorkspaces = firstWorkspaces.filter { $0.key.space != space }
        if pending[space] != nil { pending[space] = nil } // a quiet write would re-run every observer of `pending`
        host.localDaemon().send("update-profile") { connection in
            _ = try await connection.request(UpdateProfileRequest(profile: space, defaultSessionID: .clear))
            try await connection.clearSpaceComputer(space)
        }
    }

    /// Wakes an offline Remote Space's host and notifies `onSpaceReady` once its daemon connects. A space
    /// still binding (`bind`) is shown by its bind, never twice.
    public func waitUntilReady(space: ProfileID, windowID: String?) {
        guard bindTasks[space] == nil else { return }
        switch resolution(for: space) {
        case .local, .cloud: return
        case .remote(let daemon):
            ready(space, daemon, windowID)
            return
        case .connecting(_, let machineID):
            // Who asked decides once, here, for every Space path: a host the person disconnected connects again only for
            // the person's own act in this app; the CLI, MCP, the socket, a page and background work leave it offline.
            if let machineID, ActionRunScope.isPersonsOwnAction() || host.arrivalDeadline(machineID) != nil { host.reconnectMachine(machineID) }
        }
        waitTasks[space]?.cancel()
        // task-owner: ends once `space`'s remote daemon connects, reverts to local, or is superseded.
        waitTasks[space] = Task { [weak self] in
            guard let self else { return }
            for await ready in ObservationStream({ [weak self] () -> DaemonService? in
                guard let self else { return nil }
                if case .remote(let daemon) = self.resolution(for: space) { return daemon }
                return nil
            }) {
                guard !Task.isCancelled else { return }
                if let ready {
                    self.waitTasks[space] = nil
                    self.ready(space, ready, windowID)
                    return
                }
            }
        }
    }

    /// Cancels any tracked tasks for a deleted space.
    public func forget(space: ProfileID) {
        bindTasks.removeValue(forKey: space)?.cancel()
        waitTasks.removeValue(forKey: space)?.cancel()
        retriesOwnReady[space] = nil
        firstWorkspaces = firstWorkspaces.filter { $0.key.space != space }
        if pending[space] != nil { pending[space] = nil }
    }

    // MARK: Private

    /// Only an explicit binding makes a Remote Space: a space that merely follows one remote session stays on this Mac.
    private func targetSessionID(for space: ProfileID, store: DaemonStore, localSession: String?) -> String? {
        store.profile(space)?.defaultSessionID.flatMap { $0.isEmpty ? nil : $0 }
    }
}
