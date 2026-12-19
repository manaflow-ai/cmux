/// Native state for the SSH peer Full access notice. It stays beside the transport without
/// adding more policy to the page wire.
@MainActor public final class AgentPaneRemoteFullAccess {
    public var onNeeded: (@MainActor (AgentPaneRemoteApprovals) -> Void)?
    public var allows: @MainActor (AgentPaneRemoteApprovals) -> Bool = { _ in false }
}
