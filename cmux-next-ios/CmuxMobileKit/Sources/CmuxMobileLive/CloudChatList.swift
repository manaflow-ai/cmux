import CmuxMobileAgentChat
import CmuxMobileDesign
import Foundation

/// A Cloud machine can hold every chat it ever ran: the list draws the newest page
/// of them and follows the server's cursor as the reader nears its end.
///
/// acpmux reads the page (`_acpmux/sessions {topLevelOnly, limit}`: no side chat or session
/// another chat's agent started); the phone keeps this machine's own chats (no peer's) and
/// sorts them itself, newest `updatedAt` first (else the last turn's end), ties by id.
public enum CloudChatList {
    public static let pageSize = 12

    /// The chats acpmux read and the cursor immediately after them.
    public struct Listed: Equatable, Sendable {
        public private(set) var ids: [String]
        public private(set) var nextCursor: String?
        public var hasOlder: Bool { nextCursor != nil }
        /// The rows as the reply sent them, for a chat the watch has not told the hub of yet.
        var rows: [String: AcpmuxSession]

        init(ids: [String], nextCursor: String?, rows: [String: AcpmuxSession]) {
            (self.ids, self.nextCursor, self.rows) = (ids, nextCursor, rows)
        }

        public static func == (lhs: Listed, rhs: Listed) -> Bool {
            lhs.ids == rhs.ids && lhs.nextCursor == rhs.nextCursor
        }

        public mutating func append(_ older: Listed) {
            var seen = Set(ids)
            ids.append(contentsOf: older.ids.filter { seen.insert($0).inserted })
            rows.merge(older.rows) { current, _ in current }
            nextCursor = older.nextCursor == nextCursor ? nil : older.nextCursor
        }

        public mutating func updateFront(_ recent: Listed) {
            var seen = Set(recent.ids)
            ids = recent.ids + ids.filter { seen.insert($0).inserted }
            rows.merge(recent.rows) { _, latest in latest }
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

    nonisolated static func params(after cursor: String?) -> JSONValue {
        var params: [String: JSONValue] = ["topLevelOnly": .bool(true), "limit": .number(Double(pageSize))]
        if let cursor { params["cursor"] = .string(cursor) }
        return .object(params)
    }

    @MainActor public static func read(_ hub: AcpmuxHub, after cursor: String? = nil) async throws -> Listed {
        try listed(await hub.request("_acpmux/sessions", params(after: cursor), timeout: .seconds(20)))
    }

    /// A `_acpmux/sessions` reply as the list (``Listed/sessions(in:)`` sorts and filters it).
    nonisolated static func listed(_ reply: JSONValue) throws -> Listed {
        guard let entries = reply["sessions"]?.arrayValue else { throw CocoaError(.coderReadCorrupt) }
        let rows = entries.compactMap(AcpmuxSession.init)
        guard rows.count == entries.count else { throw CocoaError(.coderReadCorrupt) }
        var ids = Set<String>()
        return Listed(ids: rows.map(\.id).filter { ids.insert($0).inserted }, nextCursor: reply["nextCursor"]?.stringValue,
                      rows: Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }))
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
    /// unavailable: only once the hub read the machine's whole list on this connection and the chat
    /// is not in it. Until then it may be one of the older chats still on their way (the list comes
    /// in pages, CMUX-563), and the list shows instead. A chat already opened is never reported.
    public static func preferredUnavailable(_ preferred: String?, sessions: [String: AcpmuxSession],
                                            listWhole: Bool, opened: Bool) -> Bool {
        guard let preferred, !opened else { return false }
        return listWhole && sessions[preferred] == nil
    }
}
