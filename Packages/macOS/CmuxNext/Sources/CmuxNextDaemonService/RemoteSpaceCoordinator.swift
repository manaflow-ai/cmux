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

    public var daemon: DaemonService? {
        switch self {
        case .local(let daemon), .remote(let daemon): daemon
        case .connecting: nil
        }
    }

    public var isRemote: Bool {
        switch self {
        case .local: false
        case .remote, .connecting: true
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
        public let isOffline: @MainActor @Sendable () -> Bool

        public init(machineID: String, label: String, daemon: DaemonService, isOffline: @escaping @MainActor @Sendable () -> Bool) {
            self.machineID = machineID
            self.label = label
            self.daemon = daemon
            self.isOffline = isOffline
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
        public var closeTemporaryLocalWorkspace: @MainActor (String) -> Void
        public var onSpaceReady: @MainActor (ProfileID, DaemonService, String?) -> Void

        public init(localDaemon: @escaping @MainActor () -> DaemonService,
                    daemonForSession: @escaping @MainActor (String) -> DaemonService?,
                    daemonForMachine: @escaping @MainActor (String) -> DaemonService?,
                    machineName: @escaping @MainActor (String) -> String?,
                    machineIDForRecord: @escaping @MainActor (SessionRecord) -> String?,
                    connectSSH: @escaping @MainActor (String, Bool) throws -> ConnectedSSH,
                    reconnectMachine: @escaping @MainActor (String) -> Void,
                    closeTemporaryLocalWorkspace: @escaping @MainActor (String) -> Void,
                    onSpaceReady: @escaping @MainActor (ProfileID, DaemonService, String?) -> Void) {
            self.localDaemon = localDaemon
            self.daemonForSession = daemonForSession
            self.daemonForMachine = daemonForMachine
            self.machineName = machineName
            self.machineIDForRecord = machineIDForRecord
            self.connectSSH = connectSSH
            self.reconnectMachine = reconnectMachine
            self.closeTemporaryLocalWorkspace = closeTemporaryLocalWorkspace
            self.onSpaceReady = onSpaceReady
        }
    }

    private let host: Host
    /// Spaces bound to a remote host that has not persisted its `registry_id` yet.
    public private(set) var pending: [ProfileID: PendingHost] = [:]
    @ObservationIgnored private var bindTasks: [ProfileID: Task<Void, Never>] = [:]
    @ObservationIgnored private var waitTasks: [ProfileID: Task<Void, Never>] = [:]

    public init(host: Host) {
        self.host = host
    }

    /// The target computer of `space`. Never falls back to this Mac when `space` is bound to a
    /// remote computer that is still connecting or offline.
    public func resolution(for space: ProfileID) -> SpaceComputerResolution {
        if let pending = pending[space] {
            if let daemon = host.daemonForMachine(pending.machineID), daemon.connection != nil {
                return .remote(daemon)
            }
            return .connecting(label: pending.label, machineID: pending.machineID)
        }
        let local = host.localDaemon()
        let store = local.store
        let localSession = store.registryID
        let sessionID = targetSessionID(for: space, store: store, localSession: localSession)
        guard let sessionID, sessionID != localSession else { return .local(local) }
        if let remote = host.daemonForSession(sessionID) {
            if remote.connection != nil { return .remote(remote) }
            let label = host.machineName(remote.machineID) ?? store.personal.session(sessionID)?.machineName ?? sessionID
            return .connecting(label: label, machineID: remote.machineID)
        }
        let record = store.personal.session(sessionID)
        let label = record?.machineName ?? record?.sessionName ?? sessionID
        let machineID = record.flatMap(host.machineIDForRecord)
        return .connecting(label: label, machineID: machineID)
    }

    /// Friendly computer name of a Remote Space; nil for a Local Space (`This Mac`).
    public func computerLabel(for space: ProfileID) -> String? {
        switch resolution(for: space) {
        case .local: nil
        case .remote(let daemon): host.machineName(daemon.machineID) ?? daemon.identity?.session ?? daemon.machineID
        case .connecting(let label, _): label
        }
    }

    /// Connects `destination` over SSH and binds `space` to that computer. Persists `default_session_id`
    /// and `follows` on the local daemon as soon as the remote daemon reports its session id.
    public func bind(space: ProfileID, destination: String, windowID: String? = nil,
                     temporaryLocalWorkspace: String? = nil, offerInstall: Bool = true) throws {
        bindTasks[space]?.cancel()
        waitTasks[space]?.cancel()
        let connected = try host.connectSSH(destination, offerInstall)
        pending[space] = PendingHost(machineID: connected.machineID, label: connected.label)
        let daemon = connected.daemon, isOffline = connected.isOffline
        // task-owner: ends once `space` persists its remote session binding or the connect stops offline.
        bindTasks[space] = Task { [weak self] in
            for await (registryID, isConnected, offline) in ObservationStream({
                (daemon.store.registryID, daemon.connection != nil, isOffline())
            }) {
                guard let self, !Task.isCancelled else { return }
                if let registryID, isConnected {
                    self.persistBinding(space: space, sessionID: registryID)
                    self.pending[space] = nil
                    self.bindTasks[space] = nil
                    if let temporaryLocalWorkspace { self.host.closeTemporaryLocalWorkspace(temporaryLocalWorkspace) }
                    self.host.onSpaceReady(space, daemon, windowID)
                    return
                }
                if offline, daemon.startup != .connecting {
                    self.bindTasks[space] = nil
                    return
                }
            }
        }
    }

    /// Clears `space`'s remote binding so it targets This Mac again.
    public func unbindToLocal(space: ProfileID) {
        bindTasks[space]?.cancel()
        bindTasks[space] = nil
        waitTasks[space]?.cancel()
        waitTasks[space] = nil
        pending[space] = nil
        host.localDaemon().send("update-profile") { connection in
            _ = try await connection.updateProfile(space, defaultSessionID: .clear)
            _ = try await connection.setProfileFollows(space, sessionIDs: [])
        }
    }

    /// Wakes an offline Remote Space's host and notifies `onSpaceReady` once its daemon connects.
    public func waitUntilReady(space: ProfileID, windowID: String?) {
        switch resolution(for: space) {
        case .local: return
        case .remote(let daemon):
            host.onSpaceReady(space, daemon, windowID)
            return
        case .connecting(_, let machineID):
            if let machineID { host.reconnectMachine(machineID) }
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
                    self.host.onSpaceReady(space, ready, windowID)
                    return
                }
            }
        }
    }

    /// Cancels any tracked tasks for a deleted space.
    public func forget(space: ProfileID) {
        bindTasks.removeValue(forKey: space)?.cancel()
        waitTasks.removeValue(forKey: space)?.cancel()
        pending[space] = nil
    }

    // MARK: Private

    private func targetSessionID(for space: ProfileID, store: DaemonStore, localSession: String?) -> String? {
        if let explicit = store.profile(space)?.defaultSessionID, !explicit.isEmpty { return explicit }
        let remoteFollows = (store.personal.follows[space] ?? []).filter { $0 != localSession }
        return remoteFollows.count == 1 ? remoteFollows.first : nil
    }

    private func persistBinding(space: ProfileID, sessionID: String) {
        host.localDaemon().send("update-profile") { connection in
            _ = try await connection.updateProfile(space, defaultSessionID: .set(sessionID))
            _ = try await connection.setProfileFollows(space, sessionIDs: [sessionID])
        }
    }
}
