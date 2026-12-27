import CmuxNextDaemon
import Foundation

/// Wakes and attaches a paused Cloud V3 machine (`cloud.machine.connect`, strictly user-initiated)
/// before `SSHChatMoveRun` transfers a chat, then waits briefly for `acpmux` to report it connected.
public nonisolated struct SSHChatMoveWake: Sendable {
    public typealias ReadPeers = @Sendable () async -> [CloudMoveTargetRules.PeerState]

    public let maxChecks: Int
    public let pollInterval: Duration

    public init(maxChecks: Int = 10, pollInterval: Duration = .milliseconds(300)) {
        self.maxChecks = max(1, maxChecks)
        self.pollInterval = pollInterval
    }

    /// Resolves the Cloud machine id, runs `cloud.machine.connect` with `.user` origin, and waits
    /// briefly for `readPeers` to observe `target` connected.
    public func attach(
        target: String,
        cloudRegistryID: String?,
        appOps: @escaping CloudAppOp,
        readPeers: @escaping ReadPeers
    ) async -> Result<[CloudMoveTargetRules.PeerState], SSHMoveRefusal> {
        let listedMachines = await cloudMachines(appOps: appOps, needed: cloudRegistryID == nil)
        guard let machineID = CloudMoveTargetRules.resolveCloudMachineID(
            target: target, cloudRegistryID: cloudRegistryID, listedMachines: listedMachines
        ) else {
            return .failure(SSHMoveRefusal(message: ""))
        }
        do {
            _ = try await appOps(
                "cloud.machine.connect",
                .object(["machine": .string(machineID)]),
                UUID().uuidString,
                .user
            )
        } catch {
            let detail = (error as? CloudAppOpFailure)?.description ?? error.localizedDescription
            return .failure(SSHMoveRefusal(message: detail))
        }
        let refreshed = await waitForConnectedPeer(named: target, readPeers: readPeers)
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

    private func waitForConnectedPeer(named target: String, readPeers: @escaping ReadPeers) async -> [CloudMoveTargetRules.PeerState] {
        let wanted = target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var latest = await readPeers()
        for attempt in 0..<maxChecks {
            if latest.contains(where: { $0.name.lowercased() == wanted && $0.connected }) {
                return latest
            }
            if attempt + 1 < maxChecks {
                // wakeup-allow: bounded post-attach wait (<=3s) for woken Cloud V3 peer to report connected in acpmux
                try? await Task.sleep(for: pollInterval)
                if Task.isCancelled { return latest }
                latest = await readPeers()
            }
        }
        return latest
    }
}
