import Foundation

/// What a `_acpmux/session_changed` says happened to a chat as a whole: this acpmux deleted it, or it
/// moved in from another machine.
extension AgentTurnStateFeed {
    /// A session the app's own acpmux deleted (``deletesSession(_:)``): the app deletes what it
    /// kept for it (its chat uploads).
    public static var purged: ((String) -> Void)?

    /// Whether a `_acpmux/session_changed`'s params say this acpmux deleted one of its own chats:
    /// `purged`, but not a peer's or the Cloud VM's row (`peer`: that daemon's copy left, as every
    /// chat's does when a Cloud lease ends, under the chat's own id) and not the closed copy Bring
    /// Back replaces under the same id (`replaced`). Those chats still exist.
    public nonisolated static func deletesSession(_ params: [String: Any]) -> Bool {
        params["kind"] as? String == "purged" && params["peer"] == nil && params["replaced"] as? Bool != true
    }

    /// Whether a `_acpmux/session_changed`'s params say a chat moved in to this acpmux
    /// (`transferred_in` of its own row, not a peer's): the feed's `arrived` shows it (cmux#78245).
    public nonisolated static func arrivesSession(_ params: [String: Any]) -> Bool {
        params["kind"] as? String == "transferred_in" && params["peer"] == nil
    }
}
