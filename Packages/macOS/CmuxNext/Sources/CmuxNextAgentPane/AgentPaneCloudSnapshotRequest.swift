import Foundation

/// `cloud.snapshot.list {machine?, team?}`: the composer's Cloud options menu lists the snapshots a new Cloud chat may
/// boot from (``AgentPaneCloudStart/snapshot``). A read: no gesture, and it does not count as touching the page. The
/// App answers `{snapshots: [{id, name, createdAt, machine}]}` with only ready ones, newest first (CmuxNextApp
/// `CloudStartChat.snapshotRows`).
public nonisolated struct AgentPaneCloudSnapshotRequest: Equatable, Sendable {
    public static let methods: Set<String> = ["cloud.snapshot.list"]

    /// One machine's snapshots; nil: the team's.
    public let machine: String?
    /// The team whose snapshots to read; nil: the active team.
    public let team: String?

    public init(machine: String? = nil, team: String? = nil) {
        self.machine = machine
        self.team = team
    }

    init?(method: String, params: [String: Any]?) {
        let params = params ?? [:]
        guard Self.methods.contains(method), Set(params.keys).isSubset(of: ["machine", "team"]) else { return nil }
        if let value = params["machine"] {
            guard let machine = value as? String, AgentPaneCloudStartOptions.isID(machine) else { return nil }
            self.machine = machine
        } else {
            self.machine = nil
        }
        if let value = params["team"] {
            guard let team = value as? String, AgentPaneCloudStartOptions.isID(team) else { return nil }
            self.team = team
        } else {
            self.team = nil
        }
    }
}
