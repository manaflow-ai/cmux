import Foundation

nonisolated enum LabStepKind: String, Sendable {
    case listen
    case thought
    case memory
    case workspace
    case github
    case codex
    case steer
    case replan

    var symbol: String {
        switch self {
        case .listen: "ellipsis.bubble"
        case .thought: "text.alignleft"
        case .memory: "doc.text"
        case .workspace: "square.grid.2x2"
        case .github: "arrow.triangle.branch"
        case .codex: "cpu"
        case .steer: "arrow.turn.down.right"
        case .replan: "arrow.triangle.2.circlepath"
        }
    }

    var isToolCall: Bool {
        switch self {
        case .memory, .workspace, .github, .codex: true
        case .listen, .thought, .steer, .replan: false
        }
    }
}

nonisolated enum LabStepStatus: Equatable, Sendable {
    case running
    case completed
}

nonisolated struct LabTraceStep: Identifiable, Equatable, Sendable {
    let id: UUID
    let kind: LabStepKind
    /// "Reading PR #78112": the header island, the deck and the inspector.
    var title: String
    /// "PR #78112": the ledger's left column.
    var ledgerLabel: String
    /// "PR #78112": the thought stream's tool pill.
    var pillLabel: String
    /// "Reading PR": the thought stream's stage rail.
    var stageLabel: String
    var toolName: String
    var thought: String?
    var input: String
    var output: String
    var status: LabStepStatus
    var startedAt: Date
    var duration: TimeInterval

    func elapsed(at now: Date) -> TimeInterval {
        status == .running ? max(0, now.timeIntervalSince(startedAt)) : duration
    }
}
