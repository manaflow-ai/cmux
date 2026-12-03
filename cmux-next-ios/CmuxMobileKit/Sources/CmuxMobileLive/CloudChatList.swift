import CmuxMobileAgentChat
import CmuxMobileDesign
import Foundation

/// A Cloud machine can hold every chat it ever ran: the list draws the newest page
/// of them and grows by a page as the reader nears its end, instead of every chat sorted by id.
///
/// acpmux reads the page (`_acpmux/sessions {topLevelOnly, limit}`: no side chat or session
/// another chat's agent started); the phone keeps this machine's own chats (no peer's) and
/// sorts them itself, newest `updatedAt` first (else the last turn's end), ties by id.
public enum CloudChatList {
    public static let pageSize = 100

    /// The first `shown` chats acpmux read, and whether older ones follow.
    public struct Listed: Equatable, Sendable {
        public var ids: [String]
        public var hasOlder: Bool
        /// The rows as the reply sent them, for a chat the watch has not told the hub of yet.
        var rows: [String: AcpmuxSession]

        public init(ids: [String] = [], hasOlder: Bool = false) {
            (self.ids, self.hasOlder, rows) = (ids, hasOlder, [:])
        }

        public static func == (lhs: Listed, rhs: Listed) -> Bool {
            lhs.ids == rhs.ids && lhs.hasOlder == rhs.hasOlder
        }

        /// The listed chats in the phone's order (``CloudChatList/newest(_:)``), each as the hub
        /// knows it now (the watch keeps it current), else as the reply sent it.
        @MainActor public func sessions(in hub: AcpmuxHub) -> [AcpmuxSession] {
            CloudChatList.newest(ids.compactMap { hub.sessions[$0] ?? rows[$0] })
        }
    }

    /// This machine's own chats (no peer's), newest `updatedAt` first, else the last turn's end,
    /// ties by id.
    public static func newest(_ sessions: some Collection<AcpmuxSession>) -> [AcpmuxSession] {
        let own = sessions.filter { $0.peer == nil }
        return own.sorted { lhs, rhs in
            let left = lhs.updatedAt ?? lhs.lastTurnEndedAt ?? .distantPast
            let right = rhs.updatedAt ?? rhs.lastTurnEndedAt ?? .distantPast
            return left != right ? left > right : lhs.id < rhs.id
        }
    }

    /// The small, display-only part of a session row safe to keep in the phone cache.
    public struct CachedRow: Codable, Equatable, Identifiable, Sendable {
        public let id: String
        public let displayName: String
        public let lastPrompt: String?

        public init(_ session: AcpmuxSession) {
            id = session.id
            displayName = session.displayName
            lastPrompt = session.lastPrompt.map { String($0.prefix(300)) }
        }
    }

    public struct CachedPage: Codable, Equatable, Sendable {
        public let rows: [CachedRow]
        public let hasOlder: Bool

        public init(rows: [CachedRow], hasOlder: Bool) {
            self.rows = rows
            self.hasOlder = hasOlder
        }
    }

    /// The params of a list read of the first `shown` chats.
    nonisolated static func params(shown: Int) -> JSONValue {
        .object(["topLevelOnly": .bool(true), "limit": .number(Double(max(shown, 1)))])
    }

    /// Reads the first `shown` of this machine's chats from its acpmux.
    @MainActor public static func newest(_ hub: AcpmuxHub, shown: Int) async throws -> Listed {
        try listed(await hub.request("_acpmux/sessions", params(shown: shown), timeout: .seconds(20)))
    }

    /// A `_acpmux/sessions` reply as the list (``Listed/sessions(in:)`` sorts and filters it).
    nonisolated static func listed(_ reply: JSONValue) throws -> Listed {
        guard let entries = reply["sessions"]?.arrayValue else { throw CocoaError(.coderReadCorrupt) }
        let rows = entries.compactMap(AcpmuxSession.init)
        guard rows.count == entries.count else { throw CocoaError(.coderReadCorrupt) }
        var listed = Listed(ids: rows.map(\.id), hasOlder: reply["nextCursor"]?.stringValue != nil)
        listed.rows = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return listed
    }

    /// The list's end (``PagedListEdge``), from the page acpmux sent: more chats after it is
    /// `.more` (a page more is asked for as the reader nears the end), a spinner while that read
    /// runs, Try Again when it failed, and the end once acpmux sent the machine's last chat.
    public static func edge(hasOlder: Bool, readingMore: Bool, failure: String?) -> PagedListEdge {
        guard hasOlder else { return .end }
        guard readingMore else { return .more }
        return failure.map { _ in .failed(String(localized: "Couldn't load older chats.")) } ?? .loading
    }

    /// Whether the chat the phone was asked to open (a notification, a link) is reported
    /// unavailable: once the hub read the machine's whole list on this connection and the chat
    /// is not in it, or the machine said it has no such chat (`missing`: a read by id,
    /// ``AcpmuxHub/isMissing(_:)``; the hub holds a capped set and reads a pinned chat by id).
    /// Until then it may be one of the older chats still on their way (the list comes in pages,
    /// CMUX-563), and the list shows instead. A chat already opened is never reported.
    public static func preferredUnavailable(_ preferred: String?, sessions: [String: AcpmuxSession],
                                            listWhole: Bool, opened: Bool, missing: Bool = false) -> Bool {
        guard let preferred, !opened, sessions[preferred] == nil else { return false }
        return listWhole || missing
    }
}
