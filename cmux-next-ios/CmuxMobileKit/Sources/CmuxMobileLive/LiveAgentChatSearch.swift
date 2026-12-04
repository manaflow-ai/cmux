import CmuxMobileAgentChat
import CmuxMobileModel
import Foundation

/// CHATS-SEARCH: the Chats list's search and its Archived scope, done by the Mac's acpmux over every
/// chat it has (`_acpmux/sessions {query, archived}`, capability `session-list-query-v1`, acpmux
/// `session_list_search.rs`), before it pages. A search with no match answers empty, with no cursor,
/// in one round trip; before, the phone filtered only the pages it held, and the list read every
/// page of the Mac's chats (100 at a time) before it could say "No Results".
extension LiveWorkspaceCreationBackend {
    /// The acpmux capability that searches the list before it is paged (acpmux `capabilities.rs`).
    nonisolated static let chatSearchCapability = "session-list-query-v1"

    /// The capability this Mac's acpmux named when it last initialized. A link that is down keeps
    /// it: the Mac still searches, so the ask says the Mac can't be reached (and is asked again once
    /// it is back) instead of the phone filtering the rows it holds, which said "No Results" for a
    /// Mac that was only asleep (pair 1, 2026-12-03). An older acpmux never named it.
    public func searchesAgentChats(on macID: String) -> Bool {
        link.target?.macID == macID && acpmux?.capabilities.contains(Self.chatSearchCapability) == true
    }

    public func agentChats(on macID: String, matching search: AgentChatSearch, cursor: String?) async throws -> AgentChatPage {
        // As the list's own read: a link that is down, or a channel coming back, is an interruption.
        let acpmux = try await chatsAcpmux(macID)
        let reply: JSONValue
        do {
            reply = try await acpmux.request("_acpmux/sessions", .object(Self.searchParams(search, cursor: cursor)),
                                             timeout: .seconds(20))
        } catch let error as AcpmuxConnection.RPCError {
            throw WorkspaceCreationError(error.message, isForPerson: true)
        } catch where AcpmuxHub.isChannelFailure(error) {
            throw ConnectionInterrupted()
        }
        return Self.chatPage(reply)
    }

    /// The read of a search's page: the list's own filters (`topLevelOnly`, this Mac's chats only,
    /// `localOnly`, so no page is spent on a peer's match the list drops), its words and its scope.
    nonisolated static func searchParams(_ search: AgentChatSearch, cursor: String?) -> [String: JSONValue] {
        var params: [String: JSONValue] = [
            "topLevelOnly": .bool(true), "localOnly": .bool(true), "archived": .bool(search.archived),
            "limit": .number(Double(chatPageSize)),
        ]
        if !search.query.isEmpty { params["query"] = .string(search.query) }
        if let cursor { params["cursor"] = .string(cursor) }
        return params
    }
}
