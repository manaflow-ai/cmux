public import CmuxNextDaemon
import Foundation
import CmuxNextCompat

/// The daemon's capabilities and its socket, for callers that open their own connection.
extension DaemonService: DaemonServiceEndpoint, DaemonRecoveryTarget, DaemonHealthTarget, AgentUpdateDaemonTarget {
    public var daemonConnectingMessage: String { RefusalStrings.daemonConnecting }
    public func describeFailure(_ error: any Error) -> String { RefusalStrings.describe(error) }
    public var recoveryTarget: any DaemonRecovering { recovery }
    public var isDaemonNotAnswering: Bool { recovery.daemonNotAnswering }
    public var isPolicyBlocked: Bool { policyBlock.isBlocked }
    public func setHoldsReplace(_ holds: @escaping @Sendable () -> Bool) { recovery.holdsReplace = holds }
    public func retryRecoveryNow() { recovery.retryNow() }
    public func supports(_ capability: String) -> Bool { store.supports(capability) }

    /// The socket for dedicated terminal attachments (re-read on reconnect).
    public func endpoint() async throws -> DaemonEndpoint {
        if policyBlock.isBlocked { throw DaemonError.endpointBlocked("turned off by your organization") }
        if connection == nil, startup == .connecting, isStarting { await firstConnection() }
        guard let connection, let endpoint = await connection.endpoint else { throw DaemonError.notConnected }
        return endpoint
    }

    /// The socket for a terminal attachment: the first connection's (``launchEndpoint``) while the main actor has
    /// not taken it over yet, read without the main actor; else ``endpoint()``.
    public nonisolated func attachEndpoint() async throws -> DaemonEndpoint {
        if !policyBlock.isBlocked, let early = launchEndpoint.value { return early }
        return try await endpoint()
    }
}

extension DaemonService {
    /// Keys typed into a terminal being created go to this daemon at once (cx-wb5.78): the local
    /// daemon only, whose give-backs the app listens to.
    public var queuesCreatingInput: Bool { isLocal && supports(DaemonCapability.terminalInputWhileCreating.rawValue) }

    /// The input of a view whose terminal `terminalID` is still being created goes to this daemon
    /// by that id until `targetKnown` (cx-wb5.78), and a close of the view cancels it (`creating-input-cancel-v1`); nil when the daemon does not queue such input.
    public func creatingInput(_ terminalID: TerminalID?, targetKnown: @escaping @Sendable () -> Bool) -> CreatingTerminalInput? {
        guard let id = terminalID?.rawValue, let connection, queuesCreatingInput else { return nil }
        return CreatingTerminalInput(terminalID: id, connection: connection, cancels: supports(DaemonCapability.creatingInputCancel.rawValue), targetKnown: targetKnown)
    }
}

/// The first connection's socket while only the startup task holds it (``DaemonService/launchEndpoint``).
public nonisolated final class LaunchEndpointSlot: Sendable {
    private nonisolated struct State: Sendable {
        var generation: UInt64 = 0
        var endpoint: DaemonEndpoint?
    }

    private let state = Mutex(State())
    public init() {}
    public var value: DaemonEndpoint? { state.withLock { $0.endpoint } }

    func prepareAttachment(from prestart: DaemonPrestart) -> @Sendable () async -> DaemonPrestart.Outcome {
        let publish = publisher()
        // task-owner: runTask joins this attempt and cancels it on shutdown. Start it before the main actor
        // begins synchronous window restore, so restored terminals can attach during layout.
        let early = Task.detached(priority: .userInitiated) {
            let outcome = await prestart.outcome()
            if case .success(let (connection, identity)) = outcome,
               case .keep = DaemonService.launchVersionCheck(identity: identity, bundled: await prestart.bundledBuild.value),
               let endpoint = await connection.endpoint, !Task.isCancelled,
               publish(endpoint) {
                DaemonService.launchMark("daemon.launch_attachment_endpoint_ready")
            }
            return outcome
        }
        return { @Sendable in
            await withTaskCancellationHandler { await early.value } onCancel: {
                early.cancel()
                prestart.cancel()
            }
        }
    }

    /// An in-flight prestart may finish after shutdown. Its publisher cannot restore a cleared socket.
    func publisher() -> @Sendable (DaemonEndpoint) -> Bool {
        let generation = state.withLock { $0.generation }
        return { [self] endpoint in
            state.withLock {
                guard $0.generation == generation else { return false }
                $0.endpoint = endpoint
                return true
            }
        }
    }

    public func set(_ endpoint: DaemonEndpoint?) {
        state.withLock {
            if endpoint == nil { $0.generation &+= 1 }
            $0.endpoint = endpoint
        }
    }
}

/// Which machine this service reaches.
extension DaemonService {
    public var isLocal: Bool { machineID == "local" }

    /// Directory new terminals start in: the Mac's home for the local
    /// daemon; nil (the machine's own default) on a Cloud machine, where a
    /// Mac path does not exist.
    public var defaultCwd: String? { isLocal ? NSHomeDirectory() : nil }
}
