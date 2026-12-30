public import Foundation

/// Every Chief home's agent tab host starts with it: `chief:<home id>`.
public nonisolated let chiefHomeTabHostPrefix = "chief:"

/// `CMUX_NEXT_CLASSIC_HOME=1` in the app's launch environment, read once at launch.
public nonisolated let homeDockClassicAtLaunch = ProcessInfo.processInfo.environment["CMUX_NEXT_CLASSIC_HOME"] == "1"

/// Unread conversation raw ids read by `ChiefSidebar.isUnread(_:in:)` without coupling
/// `CmuxNextAgentLanes` to `CmuxNextHomeEngine`.
@MainActor
public protocol HomeUnreadConversationsProviding: AnyObject {
    var unreadConversationRawIDs: [String] { get }
}
