import CmuxNextDaemon
import Foundation

/// Wakes and attaches a paused Cloud V3 machine (`cloud.machine.connect`, strictly user-initiated)
/// before `SSHChatMoveRun` transfers a chat, and verifies the peer is connected via the daemon's
/// reconnect wait before proceeding.
public nonisolated struct SSHChatMoveWake: Sendable {
    public typealias ReadPeers = @Sendable () async -> [CloudMoveTargetRules.PeerState]
    /// Event-driven daemon wait (`_acpmux/peer_reconnect` with `wait: true`) called once if the
    /// peer is not yet reported connected immediately after `cloud.machine.connect` completes.
    public typealias WaitForReconnect = @Sendable (_ peerName: String) async -> Void

    private let waitForReconnect: WaitForReconnect?

    public init(waitForReconnect: WaitForReconnect? = nil) {
        self.waitForReconnect = waitForReconnect
    }

    /// Requires the peer's authoritative `cloudRegistryID`, runs `cloud.machine.connect` with
    /// `.user` origin, and confirms `target` is connected in `readPeers` (awaiting the daemon's
    /// reconnect wait once if needed). Fails closed on cancellation, missing registry id, connect
    /// error, or if the peer is not observed connected.
    public func attach(
        target: String,
        cloudRegistryID: String?,
        appOps: @escaping CloudAppOp,
        readPeers: @escaping ReadPeers
    ) async -> Result<[CloudMoveTargetRules.PeerState], SSHMoveRefusal> {
        guard !Task.isCancelled,
              let machineID = CloudMoveTargetRules.resolveCloudMachineID(cloudRegistryID: cloudRegistryID) else {
            return .failure(SSHMoveRefusal(message: "wake_failed"))
        }
        do {
            _ = try await appOps(
                "cloud.machine.connect",
                .object(["machine": .string(machineID)]),
                UUID().uuidString,
                .user
            )
        } catch {
            // Never expose raw control-plane/carrier internals in user-facing move errors.
            return .failure(SSHMoveRefusal(message: "wake_failed"))
        }
        guard !Task.isCancelled else { return .failure(SSHMoveRefusal(message: "wake_failed")) }
        if let connected = connectedPeers(named: target, in: await readPeers()) {
            return .success(connected)
        }
        guard !Task.isCancelled, let waitForReconnect else {
            return .failure(SSHMoveRefusal(message: "wake_failed"))
        }
        await waitForReconnect(target)
        guard !Task.isCancelled,
              let connected = connectedPeers(named: target, in: await readPeers()) else {
            return .failure(SSHMoveRefusal(message: "wake_failed"))
        }
        return .success(connected)
    }

    private func connectedPeers(
        named target: String,
        in peers: [CloudMoveTargetRules.PeerState]
    ) -> [CloudMoveTargetRules.PeerState]? {
        let wanted = target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard peers.contains(where: { $0.name.lowercased() == wanted && $0.connected }) else { return nil }
        return peers
    }
}
