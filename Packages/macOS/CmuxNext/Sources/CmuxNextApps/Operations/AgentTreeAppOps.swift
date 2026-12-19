/// `agent_tree.list` (`cmux.agent_tree.list()`, scope `agent_tree:read`): a
/// read-only structural view of the Chief and the agent lanes the app already
/// holds. The projection intentionally contains no prompts, transcripts,
/// folders, task text or secrets.
public nonisolated struct AgentTreeAppOps: AppHostCapabilityHandler {
    private let snapshot: @MainActor @Sendable () -> AgentTreeSnapshot

    /// - Parameter snapshot: Reads the current lane stores at call time.
    public init(snapshot: @escaping @MainActor @Sendable () -> AgentTreeSnapshot) {
        self.snapshot = snapshot
    }

    /// The capability family supplied on the verified-app provider channel.
    public var families: Set<String> { ["agent_tree"] }

    /// Answers `agent_tree.list` with `{chief, nodes, compaction}`.
    /// - Parameter request: The supervisor-admitted call.
    /// - Returns: A structural snapshot with active compactor slots.
    /// - Throws: `operation.unsupported` for another op, or `validation.invalid` for params.
    public func handle(_ request: AppHostCapabilityRequest) async throws(AppHostCapabilityError) -> AppJSON {
        guard request.op == "agent_tree.list" else { throw .unsupported(request.op) }
        guard request.params == .null || request.params.objectValue?.isEmpty == true else {
            throw AppHostCapabilityError(code: "validation.invalid", message: "agent_tree.list takes no params")
        }
        return await snapshot().appJSON
    }
}

/// A Chief root in an ``AgentTreeSnapshot``. `participant` is the opaque
/// ACPmux identity, when the running Chief supplied one.
public nonisolated struct AgentTreeChief: Equatable, Sendable {
    public let id: String
    public let participant: String?
    public let state: String

    public init(id: String, participant: String? = nil, state: String) {
        self.id = id
        self.participant = participant
        self.state = state
    }

    fileprivate var appJSON: AppJSON {
        ["id": .string(id), "participant": participant.map(AppJSON.string) ?? .null, "state": .string(state)]
    }
}

/// One node in the read-only agent tree. IDs and parent keys are structural
/// identifiers only. Display text, paths and prompts are deliberately absent.
public nonisolated struct AgentTreeNode: Equatable, Sendable {
    public let id: String
    public let kind: String
    public let parentID: String?
    public let parentKey: String?
    public let state: String
    public let harness: String?

    public init(id: String, kind: String, parentID: String? = nil, parentKey: String? = nil,
                state: String, harness: String? = nil) {
        self.id = id
        self.kind = kind
        self.parentID = parentID
        self.parentKey = parentKey
        self.state = state
        self.harness = harness
    }

    fileprivate var appJSON: AppJSON {
        ["id": .string(id), "kind": .string(kind), "parent_id": parentID.map(AppJSON.string) ?? .null,
         "parent_key": parentKey.map(AppJSON.string) ?? .null, "state": .string(state),
         "harness": harness.map(AppJSON.string) ?? .null]
    }
}

/// An active Chief compactor session. The app reports active rows only. The
/// configured pool capacity is intentionally omitted because it is not part
/// of the lane watch and would otherwise be guessed from session names.
public nonisolated struct AgentTreeCompaction: Equatable, Sendable {
    public let slots: [AgentTreeNode]

    public init(slots: [AgentTreeNode]) { self.slots = slots }

    fileprivate var appJSON: AppJSON {
        ["active": .number(Double(slots.count)), "slots": .array(slots.map(\.appJSON))]
    }
}

/// The complete read-only projection returned by `agent_tree.list`.
public nonisolated struct AgentTreeSnapshot: Equatable, Sendable {
    public let chief: AgentTreeChief?
    public let nodes: [AgentTreeNode]
    public let compaction: AgentTreeCompaction

    public init(chief: AgentTreeChief?, nodes: [AgentTreeNode], compaction: AgentTreeCompaction) {
        self.chief = chief
        self.nodes = nodes
        self.compaction = compaction
    }

    fileprivate var appJSON: AppJSON {
        ["chief": chief?.appJSON ?? .null, "nodes": .array(nodes.map(\.appJSON)), "compaction": compaction.appJSON]
    }
}
