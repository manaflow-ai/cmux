import Foundation

/// Mark Tab as Unread (cx-ncc.78, Codex parity). The agent engine keeps no unread mark yet, so the
/// command does nothing until it does.
public struct AgentPaneMarkUnread {
    let model: AgentPaneModel

    public init(_ model: AgentPaneModel) { self.model = model }

    /// Always false: nothing keeps the mark.
    public func run() async -> Bool { false }
}
