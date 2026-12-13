import Foundation

/// `cloud.snapshot.list {machine?}`: the composer's Cloud options menu lists the snapshots a new Cloud chat may boot from
/// (``AgentPaneCloudStart/snapshot``). A read: no gesture, and it does not count as touching the page. The App answers
/// `{snapshots: [{id, name, createdAt, machine}]}` with only ready ones, newest first (CmuxNextApp `CloudStartChat.snapshotRows`).
public nonisolated struct AgentPaneCloudSnapshotRequest: Equatable, Sendable {
    public static let methods: Set<String> = ["cloud.snapshot.list"]

    /// One machine's snapshots; nil: the team's.
    public let machine: String?

    public init(machine: String? = nil) { self.machine = machine }

    init?(method: String, params: [String: Any]?) {
        let params = params ?? [:]
        guard Self.methods.contains(method), Set(params.keys).isSubset(of: ["machine"]) else { return nil }
        if let value = params["machine"] {
            guard let machine = value as? String, AgentPaneCloudStartOptions.isID(machine) else { return nil }
            self.machine = machine
        } else {
            self.machine = nil
        }
    }
}
