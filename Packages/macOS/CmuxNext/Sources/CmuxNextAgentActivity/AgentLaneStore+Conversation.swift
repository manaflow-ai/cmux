import Foundation

extension AgentLaneStore {
    /// This Mac's acpmux run that has conversation `session` of `harness` (its lane's `agentSession`), the one a
    /// terminal holds first: the chat whose tab a hand-off's terminal replaced. Nil when no run of this Mac has it.
    public func run(having session: String, harness: String) -> String? {
        let having = lanes.values.filter { $0.peer == nil && $0.agentSession == session && ($0.harness == nil || $0.harness == harness) }
            .sorted { $0.id < $1.id }
        return (having.first { $0.watches } ?? having.first)?.id
    }
}
