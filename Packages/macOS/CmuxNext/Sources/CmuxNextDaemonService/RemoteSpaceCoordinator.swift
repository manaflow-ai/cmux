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

    /// A host of the person's own (an SSH computer), live or connecting: not this Mac and not a cmux Cloud Space,
    /// whose new workspace shows its own creation view. A window waiting for such a Space's first workspace draws
    /// nothing of another Space (remote-spaces-DESIGN.md D3).
    public var isHost: Bool {
        switch self {
        case .remote, .connecting: true
        case .local, .cloud: false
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
    /// Each window's wait for a Space's host (``waitUntilReady(space:windowID:)``): one window's wait never replaces another's.
    @ObservationIgnored private var waitTasks: [SpaceWindow: Task<Void, Never>] = [:]
    /// Each window's next ready of a Space that belongs to a new workspace waiting for the host there (``refusal``): that
    /// run makes the workspace, and the ready only shows the space in that window, so one Cmd-N while the host connects
    /// makes exactly one, and another window's first workspace still comes.
    @ObservationIgnored private var retriesOwnReady: [SpaceWindow: Int] = [:]

    private struct SpaceWindow: Hashable {
        let space: ProfileID
        let windowID: String?
    }
    /// Each window's first workspace of a Space while its create runs on a remote computer: one act, one workspace.
    public let firstWorkspaces = FirstWorkspaces()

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

    /// Whether `space` is bound to an SSH host this Mac no longer has: no pending bind, no daemon serves its session, and
    /// the loaded home registry holds no record of that session (the person forgot the host, here or on another Mac).
    /// Its windows do not wait for that host (``keepsWindows(in:)``): no connect would ever end the wait. Accepted risk: a
    /// host bound while its first connect has not written its record yet, and then the app relaunched with the host
    /// offline, reads forgotten until the host connects (the window falls back; the Space still names the host).
    public func hostForgotten(_ space: ProfileID) -> Bool {
        let store = host.localDaemon().store
        guard pending[space] == nil, store.personal.isLoaded, !store.isProvisional,
              let sessionID = targetSessionID(for: space, store: store, localSession: store.registryID),
              sessionID != store.registryID, host.daemonForSession(sessionID) == nil else { return false }
        return store.personal.session(sessionID) == nil && store.personal.session(sessionID.lowercased()) == nil // a hand-typed id's case
    }

    /// The Space a window in `space` goes to when `space`'s host was forgotten (``hostForgotten(_:)``) and the window has
    /// no workspace in another Space: the Default Space, or when that is `space` itself or not on This Mac, the first
    /// Space on This Mac (never a host's, which can wait, nor a cmux Cloud Space, whose new workspace starts a machine).
    /// A Space of `space`'s own instance first (`instance`: a Space's instance, the window's is its Space's); when its
    /// instance has no Space of This Mac left, the Default Space (the window enters it across instances: never left in the
    /// removed host's Space). Nil for any other Space.
    public func spaceAway(from space: ProfileID, instance: (ProfileID) -> String? = { _ in nil }) -> ProfileID? {
        guard hostForgotten(space) else { return nil }
        let spaces = [ProfileID.defaultProfile] + host.localDaemon().store.profileIDs, own = instance(space)
        let local = { (other: ProfileID) -> Bool in
            guard other != space, case .local = self.resolution(for: other) else { return false }
            return true
        }
        return spaces.first { instance($0) == own && local($0) } ?? (local(.defaultProfile) ? .defaultProfile : nil)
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
    /// (``hostOnItsWay(_:)``) and `waits`, it waits for the host (``Host/arrivalDeadline``, observation driven), runs
    /// `again` in its place and answers the first failure of the work `again` started; else, or when the host does
    /// not come, it fails in the state's words: `onItsWay(name)` while the host connects, `offline` otherwise. `space`
    /// nil: the run named another machine, which it never waits for. `windowID`: the window the run makes it in.
    public func refusal(_ space: ProfileID?, window windowID: String?, waits: Bool, onItsWay: @escaping @MainActor (String) -> String,
                        offline: String, again: @escaping @MainActor () -> [ActionWork]) -> ActionWork {
        let deadline = space.flatMap { waits ? arrivalDeadline(of: $0) : nil }, slot = space.map { SpaceWindow(space: $0, windowID: windowID) }
        if let slot, deadline != nil { retriesOwnReady[slot, default: 0] += 1 }
        return Task { [weak self] in
            if let space, let deadline, await self?.arrives(space, within: deadline) == true { for work in again() { if let failure = await work.value { return failure } }; return nil }
            if let slot, deadline != nil { self?.releaseReady(slot) } // the host did not come: its later ready makes the first one again
            return ActionWorkFailure(space.flatMap { self?.hostOnItsWay($0) }.map(onItsWay) ?? offline)
        }
    }

    /// Notifies ``Host/onSpaceReady`` for window `windowID`, which makes its first workspace unless new workspaces waiting
    /// there own it (every one of them runs again on this same arrival).
    private func ready(_ space: ProfileID, _ daemon: DaemonService, _ windowID: String?) {
        let makes = retriesOwnReady.removeValue(forKey: SpaceWindow(space: space, windowID: windowID)) == nil
        firstWorkspaces.noteReady(space: space, window: windowID, makesWorkspace: makes)
        host.onSpaceReady(space, daemon, windowID, makes)
    }

    /// One waiting new workspace gave up (its host did not come in time).
    private func releaseReady(_ slot: SpaceWindow) {
        guard let count = retriesOwnReady[slot] else { return }
        retriesOwnReady[slot] = count > 1 ? count - 1 : nil
    }

    /// Ends every window's wait for `space`'s host and forgets the new workspaces that waited for it.
    private func endWaits(of space: ProfileID) {
        for slot in waitTasks.keys where slot.space == space { waitTasks.removeValue(forKey: slot)?.cancel() }
        retriesOwnReady = retriesOwnReady.filter { $0.key.space != space }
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
                     temporaryLocalWorkspace: (@MainActor @Sendable () -> String?)? = nil, offerInstall: Bool = true,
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
            for slot in self.waitTasks.keys where slot.space == space { self.waitTasks.removeValue(forKey: slot)?.cancel() }
            // Read once the binding is saved: a page pressed Create before its first workspace was made finds it now.
            if let temporary = temporaryLocalWorkspace?() { self.host.closeTemporaryLocalWorkspace(temporary) }
            if showsWhenReady { self.ready(space, daemon, windowID) }
        }
    }

    /// Clears `space`'s remote binding so it targets This Mac again. `follows` is kept: the workspaces the
    /// space shows stay in it, on the computer they run on.
    public func unbindToLocal(space: ProfileID) {
        bindTasks[space]?.cancel()
        bindTasks[space] = nil
        endWaits(of: space)
        firstWorkspaces.forget(space)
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
        let slot = SpaceWindow(space: space, windowID: windowID)
        waitTasks[slot]?.cancel()
        // task-owner: ends once `space`'s remote daemon connects, reverts to local, or this window's next wait supersedes it.
        waitTasks[slot] = Task { [weak self] in
            guard let self else { return }
            for await ready in ObservationStream({ [weak self] () -> DaemonService? in
                guard let self else { return nil }
                if case .remote(let daemon) = self.resolution(for: space) { return daemon }
                return nil
            }) {
                guard !Task.isCancelled else { return }
                if let ready {
                    self.waitTasks[slot] = nil
                    self.ready(space, ready, windowID)
                    return
                }
            }
        }
    }

    /// Cancels any tracked tasks for a deleted space.
    public func forget(space: ProfileID) {
        bindTasks.removeValue(forKey: space)?.cancel()
        endWaits(of: space)
        firstWorkspaces.forget(space)
        if pending[space] != nil { pending[space] = nil }
    }

    // MARK: Private

    /// Only an explicit binding makes a Remote Space: a space that merely follows one remote session stays on this Mac.
    private func targetSessionID(for space: ProfileID, store: DaemonStore, localSession: String?) -> String? {
        store.profile(space)?.defaultSessionID.flatMap { $0.isEmpty ? nil : $0 }
    }
}
