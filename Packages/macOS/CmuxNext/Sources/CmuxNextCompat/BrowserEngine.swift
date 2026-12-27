public import Foundation

/// Wire engine tag for a frontend-rendered browser tab (`webkit` or `cef`).
public nonisolated enum DaemonBrowserEngine: String, Sendable, Hashable, Codable {
    case webkit, cef
}

/// Shared prefix of provisional tab IDs created before the daemon confirms a tab.
public nonisolated struct ProvisionalTabID: Sendable {
    public static let prefix = "pending_tab_"
    private init() {}
}
