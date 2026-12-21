/// Reports whether the agent turn state mirror is currently watching live turns.
/// Implemented by `AgentTurnStateStore` in `CmuxNextBridge`.
@MainActor
public protocol AgentTurnWatchSource: AnyObject {
    var watching: Bool { get }
}
