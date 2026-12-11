@testable import CmuxNextAgentPane
import CmuxNextDesign
import Foundation
import Testing

/// The New Tab chat store every page shares (webviews newtab/chatStore.ts, Leo 2026-10-19): a page
/// of this Mac always shares it, so its context never names `privateChatLists`.
struct NewTabPrivateChatListsTests {
    @Test func thePageContextSharesTheChatList() throws {
        let page = AgentPaneNewTab(kind: .agent)
        let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(page)) as? [String: Any])
        #expect(json["privateChatLists"] == nil)
    }
}

@MainActor @Suite(.serialized)
struct NewTabChatsMachineBoundaryTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private static let query = AgentPaneChatsQuery(text: "fixture", cursor: nil, limit: 10)

    private static var localPage: AgentPaneChatsPage {
        AgentPaneChatsPage(
            chats: [AcpmuxChat(id: "codex:local", sessionID: "local", harness: "codex",
                               title: "Local chat", updatedAt: Date(timeIntervalSince1970: 1))],
            nextCursor: "local-next", ready: true, enabled: true)
    }

    private static func keys(_ reply: [String: Any]) -> [String]? {
        ((reply["value"] as? [String: Any])?["chats"] as? [[String: Any]])?.compactMap { $0["key"] as? String }
    }

    @Test func aLocalPageStillReceivesItsIndex() async {
        let model = AgentPaneModel(host: NoHost())
        model.onChatsPage = { _ in Self.localPage }
        let reply = await model.respondToChatsPage(Self.query)
        #expect(Self.keys(reply) == ["codex:local"])
    }

    @Test func aRemoteWireBeforeHandshakeDoesNotReadTheLocalIndex() async throws {
        let model = AgentPaneModel(host: NoHost())
        let wire = AgentPaneRelayedAllowTests.RemoteWire()
        let id = try await model.transport.open(.remote(AgentPaneRemoteRoute(machine: "host") { wire }))
        defer { model.transport.close(connection: id) }
        #expect(!model.remoteChat && model.transport.remoteWire)
        var reads = 0
        model.onChatsPage = { _ in reads += 1; return Self.localPage }

        let reply = await model.respondToChatsPage(Self.query)
        #expect(Self.keys(reply) == [])
        #expect(reads == 0)
        #expect((reply["value"] as? [String: Any])?["nextCursor"] == nil)
    }

    @Test func aPageThatTurnsRemoteDuringAReadDropsTheLocalResult() async {
        let model = AgentPaneModel(host: NoHost())
        model.onChatsPage = { [weak model] _ in
            model?.remoteChat = true
            return Self.localPage
        }
        let reply = await model.respondToChatsPage(Self.query)
        #expect(Self.keys(reply) == [])
        #expect((reply["value"] as? [String: Any])?["nextCursor"] == nil)
    }
}
