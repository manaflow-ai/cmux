import Foundation

/// A Cloud machine can hold every chat it ever ran: the list draws the newest page
/// of them and grows by a page on request (Show Older Chats), instead of every chat sorted by id.
public enum CloudChatList {
    public static let pageSize = 100

    public static func newest(_ sessions: some Collection<AcpmuxSession>, shown: Int) -> (rows: [AcpmuxSession], hasOlder: Bool) {
        let own = sessions.filter { $0.peer == nil }
        let sorted = own.sorted { lhs, rhs in
            let left = lhs.updatedAt ?? lhs.lastTurnEndedAt ?? .distantPast
            let right = rhs.updatedAt ?? rhs.lastTurnEndedAt ?? .distantPast
            return left != right ? left > right : lhs.id < rhs.id
        }
        return (Array(sorted.prefix(shown)), sorted.count > shown)
    }

    /// Whether the chat the phone was asked to open (a notification, a link) is reported
    /// unavailable: only once the hub read the machine's whole list on this connection and the chat
    /// is not in it. Until then it may be one of the older chats still on their way (the list comes
    /// in pages, CMUX-563), and the list shows instead. A chat already opened is never reported.
    public static func preferredUnavailable(_ preferred: String?, sessions: [String: AcpmuxSession],
                                            listWhole: Bool, opened: Bool) -> Bool {
        guard let preferred, !opened else { return false }
        return listWhole && sessions[preferred] == nil
    }
}
