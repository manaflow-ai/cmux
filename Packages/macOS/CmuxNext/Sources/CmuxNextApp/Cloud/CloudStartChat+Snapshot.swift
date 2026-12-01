import CmuxNextAgentPane
import CmuxNextCloud
import CmuxNextDaemon
import Foundation

/// A `cloud.startChat` whose Cloud options picked a snapshot (``AgentPaneCloudStart/snapshot``): its machine is a new one
/// restored from that snapshot (`cloud.snapshot.restore`, a money op through the person's approval loop, as Restore Cloud
/// Machine runs it), which the send then pins like a machine picked in the environment picker. The Send is the person's
/// own gesture, so no second Allow. The restore's key is the send's, so the card's Retry finds the same machine rather
/// than restoring a second one.
extension CloudStartChat {
    /// The restore's idempotency key for the send `key`.
    static func snapshotRestoreKey(_ key: String) -> String { "start-chat-snapshot-" + key.lowercased() }

    /// `start` on a machine restored from its snapshot, with the snapshot spent (a rerun pins the machine, never restores again).
    func restoredFromSnapshot(_ start: AgentPaneCloudStart) async throws -> AgentPaneCloudStart {
        guard let snapshot = start.snapshot else { return start }
        let cloud = services.cloud
        let restored = try await CloudSizeLocked.naming(start.size, bytes: start.folderBytes) {
            try await cloud.machineChange("cloud.snapshot.restore", ["snapshot": .string(snapshot)], answers: "machine",
                                          key: Self.snapshotRestoreKey(start.key), allow: { true })
        }
        guard let restored, !restored.isEmpty else {
            throw CloudMove.Failure(message: CloudStartSnapshotStrings.restoreAnsweredNoMachine, sendAgain: true)
        }
        await cloud.refresh() // the restored machine joins the list the plan reads
        var next = start.onMachine(restored)
        next.snapshot = nil
        return next
    }

    /// `cloud.snapshot.list` for the composer's Cloud options: the team's ready snapshots, newest first, as
    /// `{id, name, createdAt, machine}` (`createdAt` in Unix milliseconds). A snapshot still being made or one that
    /// failed is never offered.
    static func snapshotRows(_ answer: JSONValue) -> [[String: Any]] {
        let rows = answer["snapshots"]?.arrayValue ?? []
        return rows.compactMap { row -> (Double, [String: Any])? in
            guard let id = row["id"]?.stringValue, row["status"]?.stringValue == "ready" else { return nil }
            let created = row["created_at"]?.doubleValue ?? 0
            var entry: [String: Any] = ["id": id, "createdAt": created]
            entry["name"] = row["name"]?.stringValue ?? NSNull()
            entry["machine"] = row["machine"]?.stringValue ?? NSNull()
            return (created, entry)
        }.sorted { $0.0 > $1.0 }.map(\.1)
    }
}

enum CloudStartSnapshotStrings {
    static let restoreAnsweredNoMachine = String(localized: "cloudStart.snapshot.noMachine", defaultValue: "Cloud didn't make a machine from that snapshot. Try again, or pick another snapshot.", table: "Cloud", bundle: .module.inAppLanguage)
}
