/// One marked tab as agent pages and Needs-you banners read it (`tab-attention-v1`).
public nonisolated struct AttentionTabItem: Hashable, Sendable {
    public var tabId: String
    /// The agent's one line: what the person must do there.
    public var reason: String
    public var workspaceTitle: String
    public var tabTitle: String
    /// When the agent marked it (epoch ms, from the daemon).
    public var atMs: UInt64

    public init(tabId: String, reason: String, workspaceTitle: String, tabTitle: String, atMs: UInt64) {
        self.tabId = tabId
        self.reason = reason
        self.workspaceTitle = workspaceTitle
        self.tabTitle = tabTitle
        self.atMs = atMs
    }
}

/// Minimal marked-tab seam (`AgentPaneAttentionTabs`) so `CmuxNextNotifications` reads and opens
/// Needs-you tabs without depending on `CmuxNextAgentPane`.
@MainActor
public protocol AttentionTabsProviding: AnyObject {
    var items: [AttentionTabItem] { get }
    func open(_ tabId: String) -> Bool
}
