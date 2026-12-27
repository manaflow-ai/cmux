import CmuxNextDaemon
import Foundation

/// Wakes and attaches a paused Cloud V3 machine (`cloud.machine.connect`, strictly user-initiated)
/// before `SSHChatMoveRun` transfers a chat, and verifies the peer is connected before proceeding.
public nonisolated struct SSHChatMoveWake: Sendable {
    public typealias ReadPeers = @Sendable () async -> [CloudMoveTargetRules.PeerState]
    public typealias WaitStep = @Sendable () async -> Void

    public let maxChecks: Int
    private let waitStep: WaitStep?

    public init(maxChecks: Int = 3, waitStep: WaitStep? = nil) {
        self.maxChecks = max(1, maxChecks)
        self.waitStep = waitStep
    }

    /// Resolves the authoritative Cloud machine id, runs `cloud.machine.connect` with `.user`
    /// origin, and confirms `target` is connected in `readPeers`. Fails closed on cancellation,
    /// missing identity, connect error, or if the peer does not report connected.
    public func attach(
        target: String,
        cloudRegistryID: String?,
        appOps: @escaping CloudAppOp,
        readPeers: @escaping ReadPeers
    ) async -> Result<[CloudMoveTargetRules.PeerState], SSHMoveRefusal> {
        guard !Task.isCancelled else { return .failure(SSHMoveRefusal(message: "wake_failed")) }
        let listedMachines = await cloudMachines(appOps: appOps, needed: cloudRegistryID == nil)
        guard let machineID = CloudMoveTargetRules.resolveCloudMachineID(
            target: target, cloudRegistryID: cloudRegistryID, listedMachines: listedMachines
        ) else {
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
        guard let refreshed = await verifyConnectedPeer(named: target, readPeers: readPeers) else {
            return .failure(SSHMoveRefusal(message: "wake_failed"))
        }
        return .success(refreshed)
    }

    private func cloudMachines(appOps: @escaping CloudAppOp, needed: Bool) async -> [(id: String, name: String)] {
        guard needed else { return [] }
        guard let reply = try? await appOps("cloud.machine.list", .object([:]), nil, .script),
              let rows = reply["machines"]?.arrayValue else {
            return []
        }
        return rows.compactMap { row in
            guard let id = row["id"]?.stringValue, !id.isEmpty else { return nil }
            let name = row["name"]?.stringValue ?? row["title"]?.stringValue ?? id
            return (id: id, name: name)
        }
    }

    private func verifyConnectedPeer(named target: String, readPeers: @escaping ReadPeers) async -> [CloudMoveTargetRules.PeerState]? {
        let wanted = target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for attempt in 0..<maxChecks {
            if Task.isCancelled { return nil }
            let latest = await readPeers()
            if latest.contains(where: { $0.name.lowercased() == wanted && $0.connected }) {
                return latest
            }
            if attempt + 1 < maxChecks {
                if let waitStep {
                    await waitStep()
                } else {
                    await Task.yield()
                }
            }
        }
        return nil
    }
}
