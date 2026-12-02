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

    /// The capability the Mac's acpmux named when it last initialized: a channel coming back keeps
    /// it, and the search's read waits for the channel, as the list's does.
    public func searchesAgentChats(on macID: String) -> Bool {
        canManage(on: macID) && acpmux?.capabilities.contains(Self.chatSearchCapability) == true
    }

    public func agentChats(on macID: String, matching search: AgentChatSearch, cursor: String?) async throws -> AgentChatPage {
        // As the list's own read: a channel coming back is waited for, bounded.
        let acpmux: AcpmuxHub
        do {
            acpmux = try await readyAcpmux(macID)
        } catch let error as WorkspaceCreationError where error.isForPerson {
            throw ConnectionInterrupted()
        }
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
