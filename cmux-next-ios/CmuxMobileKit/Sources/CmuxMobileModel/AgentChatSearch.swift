import Foundation

/// A search of the Mac's chats that the Mac does itself (CHATS-SEARCH): acpmux
/// `_acpmux/sessions {query, archived}`, capability `session-list-query-v1`. acpmux matches every
/// chat it has, before it pages, so the Chats list says "No Results" after one round trip instead of
/// reading every chat to filter the ones the phone held, and a match far down the list is on the
/// first page. The Archived scope is one too: the Mac's archived chats, however far down they are.
public struct AgentChatSearch: Hashable, Sendable {
    /// The words, separated by one space; empty for the whole scope (Archived with no words).
    public var query: String
    /// Archived chats only (true), or only the others (false).
    public var archived: Bool

    /// The most characters acpmux takes in a query (`chats::search::MAX_QUERY`).
    public static let mostCharacters = 256

    public init(query: String, archived: Bool) {
        self.query = query
        self.archived = archived
    }

    /// The search a list of `scope` with `query` typed shows; nil for the Chats list with no words,
    /// which reads its own pages.
    public init?(query: String, scope: AgentChatScope) {
        // The whole words that fit in what acpmux takes (`chats::search` MAX_QUERY): a longer
        // query is refused there, which would leave the search failed for as long as it is typed.
        var words = ""
        for word in query.split(whereSeparator: \.isWhitespace) {
            let next = words.isEmpty ? String(word) : words + " " + word
            // acpmux counts Unicode scalars (Rust `chars()`), not grapheme clusters.
            guard next.unicodeScalars.count <= Self.mostCharacters else { break }
            words = next
        }
        guard !words.isEmpty || scope == .archived else { return nil }
        self.init(query: words, archived: scope == .archived)
    }
}

extension AgentChatsBackend {
    /// A Mac that can't search its own chats (an older acpmux): the list filters the rows it holds.
    public func searchesAgentChats(on macID: String) -> Bool { false }

    /// A page of the list filtered on the phone, with the list's own cursor (never asked while
    /// ``searchesAgentChats(on:)`` is false).
    public func agentChats(on macID: String, matching search: AgentChatSearch, cursor: String?) async throws -> AgentChatPage {
        let page = try await agentChats(on: macID, cursor: cursor)
        let scope: AgentChatScope = search.archived ? .archived : .chats
        return AgentChatPage(chats: AgentChatListing.filter(page.chats, scope: scope, query: search.query),
                             nextCursor: page.nextCursor)
    }
}
