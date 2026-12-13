public import CmuxNextAgentPane
public import CmuxNextCloud
public import CmuxNextDaemon
public import Foundation

/// The composer's Cloud options on the app side, kept out of CmuxNextApp (the app-size rule): the snapshot list the
/// menu reads (`cloud.snapshot.list`), and a start whose snapshot pick makes its machine. A `cloud.startChat` whose
/// Cloud options picked a snapshot (``AgentPaneCloudStart/snapshot``) runs on a new machine restored from it
/// (`cloud.snapshot.restore`, a money op through the person's approval loop, as Restore Cloud Machine runs it), which
/// the send then pins like a machine picked in the environment picker. The Send is the person's own gesture, so no
/// second Allow. The restore's key is the send's, so the card's Retry finds the same machine rather than a second one.
public enum CloudStartOptions {
    /// The restore's idempotency key for the send `key`.
    public static func snapshotRestoreKey(_ key: String) -> String { "start-chat-snapshot-" + key.lowercased() }

    /// `start` on a machine restored from its snapshot (`restore(args, key)` runs `cloud.snapshot.restore` and answers
    /// the machine id), with the snapshot spent: a rerun pins the machine, never restores again.
    @MainActor public static func restored(_ start: AgentPaneCloudStart, restore: @MainActor ([String: JSONValue], String) async throws -> String?,
                                           refresh: @MainActor () async -> Void) async throws -> AgentPaneCloudStart {
        guard let snapshot = start.snapshot else { return start }
        let machine = try await CloudSizeLocked.naming(start.size, bytes: start.folderBytes) {
            try await restore(["snapshot": .string(snapshot)], snapshotRestoreKey(start.key))
        }
        guard let machine, !machine.isEmpty else { throw CloudMoveFailure(message: noMachine, sendAgain: true) }
        await refresh() // the restored machine joins the list the plan reads
        var next = start.onMachine(machine)
        next.snapshot = nil
        return next
    }

    /// The page's `cloud.snapshot.list` reply: `list(args)` runs the app op; `failure` names an error's code and text.
    @MainActor public static func listReply(_ request: AgentPaneCloudSnapshotRequest, refusal: String?, list: @MainActor ([String: JSONValue]) async throws -> JSONValue,
                                            failure: (any Error) -> (code: String?, text: String)) async -> [String: Any] {
        if let refusal { return AgentPaneReply.failure(code: refusal, message: refusal) }
        do {
            return AgentPaneReply.success(["snapshots": snapshotRows(try await list(request.machine.map { ["machine": .string($0)] } ?? [:]))])
        } catch {
            let (code, text) = failure(error)
            return AgentPaneReply.failure(code: code ?? "cloud_snapshot_list_failed", message: text, details: nil, retryable: true, origin: "native")
        }
    }

    /// `cloud.snapshot.list` for the composer's Cloud options: the team's ready snapshots, newest first, as
    /// `{id, name, createdAt, machine}` (`createdAt` in Unix milliseconds). A snapshot still being made or one that
    /// failed is never offered.
    public static func snapshotRows(_ answer: JSONValue) -> [[String: Any]] {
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

    /// What cmux-tui's start plan reads of the Cloud options (`PlanRequest` `env_vars`, `mcp_servers`); opaque here.
    public static func planFields(envVars: [AgentPaneCloudStartEnvVar], mcpServers: [String]?) -> [String: Any] {
        var fields: [String: Any] = [:]
        if !envVars.isEmpty { fields["env_vars"] = envVars.map(\.planEntry) }
        if let mcpServers { fields["mcp_servers"] = mcpServers } // [] is "none", never dropped as "not chosen"
        return fields
    }

    static let noMachine = String(localized: "cloudStart.snapshot.noMachine",
                                  defaultValue: "Cloud didn't make a machine from that snapshot. Pick another snapshot, or start on a fresh machine.", bundle: .localizedModule)
}
