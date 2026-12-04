import CmuxMobileDesign
import Foundation

/// A Cloud machine can hold every chat it ever ran: the list draws the newest page
/// of them and grows by a page as the reader nears its end, instead of every chat sorted by id.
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

    /// The list's end (``PagedListEdge``), from the page acpmux sent: more chats after it is
    /// `.more` (a page more is asked for as the reader nears the end), a spinner while that read
    /// runs, Try Again when it failed, and the end once acpmux sent the machine's last chat.
    public static func edge(hasOlder: Bool, readingMore: Bool, failure: String?) -> PagedListEdge {
        guard hasOlder else { return .end }
        guard readingMore else { return .more }
        return failure.map { _ in .failed(String(localized: "Couldn't load older chats.")) } ?? .loading
    }
}
