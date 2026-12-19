/// Read-only topology for a pane with the supervisor's `agent_tree:read` grant.
public nonisolated struct AgentTreeAppOps: AppHostCapabilityHandler {
    private let snapshot: @Sendable () async -> AgentTreeSnapshot

    /// - Parameter snapshot: Reads the current lane stores at call time.
    public init(snapshot: @escaping @Sendable () async -> AgentTreeSnapshot) {
        self.snapshot = snapshot
    }

    /// The capability family supplied on the verified-app provider channel.
    public var families: Set<String> { ["agent_tree"] }

    /// Answers `agent_tree.list` with the current forest and visible compactor slots.
    /// - Parameter request: The supervisor-admitted call.
    /// - Returns: Structural identifiers and states, without session content.
    /// - Throws: `operation.unsupported` for another op or `validation.invalid` for params.
    public func handle(_ request: AppHostCapabilityRequest) async throws(AppHostCapabilityError) -> AppJSON {
        guard request.op == "agent_tree.list" else { throw .unsupported(request.op) }
        guard request.params == .null || request.params.objectValue?.isEmpty == true else {
            throw AppHostCapabilityError(code: "validation.invalid", message: "agent_tree.list({})",
                                         details: ["op": "agent_tree.list", "expected_params": [:]])
        }
        return await snapshot().appJSON
    }
}

/// Only resolved IDs cross the app boundary. No raw tags, names, titles or prompts.
public nonisolated struct AgentTreeNode: Equatable, Sendable {
    public let id: String
    public let kind: String
    public let parentID: String?
    public let state: String
    public let slot: Int?

    public init(id: String, kind: String, parentID: String? = nil, state: String, slot: Int? = nil) {
        self.id = id
        self.kind = kind
        self.parentID = parentID
        self.state = state
        self.slot = slot
    }

    fileprivate var appJSON: AppJSON {
        var row: [String: AppJSON] = [
            "id": .string(id), "kind": .string(kind), "state": .string(state),
            "parent_id": parentID.map(AppJSON.string) ?? .null,
        ]
        if kind == "compactor" { row["slot"] = slot.map { .number(Double($0)) } ?? .null }
        return .object(row)
    }
}

/// All Chief homes and the sessions currently mirrored by the Mac.
public nonisolated struct AgentTreeSnapshot: Equatable, Sendable {
    public let chiefs: [AgentTreeNode]
    public let nodes: [AgentTreeNode]

    public init(chiefs: [AgentTreeNode], nodes: [AgentTreeNode]) {
        self.chiefs = chiefs
        self.nodes = nodes
    }

    fileprivate var appJSON: AppJSON {
        let slots = nodes.filter { $0.kind == "compactor" }
        return ["chiefs": .array(chiefs.map(\.appJSON)), "nodes": .array(nodes.map(\.appJSON)),
                "compaction": ["active": .number(Double(slots.count)), "slots": .array(slots.map(\.appJSON))]]
    }
}
