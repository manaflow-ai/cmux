import CmuxMobileAgentChat
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// CHATS-SEARCH at the backend's boundary: a Mac whose acpmux names `session-list-query-v1` is
/// asked for a search's page with its words and scope (`_acpmux/sessions {query, archived}`), this
/// Mac's top-level chats only; one that doesn't name it is never asked.
@MainActor
@Suite struct AgentChatSearchLiveTests {
    typealias Seen = AgentChatsLiveTests.Seen

    /// acpmux, with or without the search capability, answering every list read with `sess-a`.
    nonisolated static func acpmux(_ seen: Seen, searches: Bool) -> MockMacLink {
        MockMacLink { _, data in
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = object["method"] as? String else { return [] }
            let id = object["id"].map { "\($0)" } ?? "null"
            seen.acpmux(method, object["params"] as? [String: Any] ?? [:])
            func reply(_ result: String) -> Data { Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8) }
            switch method {
            case "initialize":
                let capabilities = searches ? #"["acpmux-v1","session-list-query-v1"]"# : #"["acpmux-v1"]"#
                return [reply(#"{"protocolVersion":1,"_meta":{"acpmux":{"capabilities":\#(capabilities)}}}"#)]
            case "_acpmux/watch":
                return [reply(#"{"sessions":[]}"#)]
            case "_acpmux/sessions":
                return [reply(#"{"sessions":[{"sessionId":"sess-a","title":"Fix the build","harness":"claude","cwd":"/Users/me/src/app","status":"idle","tags":{"archived":"1"}}],"nextCursor":"k9"}"#)]
            default:
                return [reply("{}")]
            }
        }
    }

    final class Hold: @unchecked Sendable { var hub: AcpmuxHub? }
    let hold = Hold()

    func connected(_ seen: Seen, searches: Bool) async throws -> LiveWorkspaceCreationBackend {
        let controller = LinkController(transport: .wireGuard, dialer: MockDialer(fail: false), accessToken: { _ in "t" })
        controller.endpoint = { LinkEndpoint(baseURL: URL(string: "https://x")!, teamID: "t", deviceID: "d", macDeviceID: $0) }
        controller.send(.target(LinkMachine.Target(macID: "m", name: "Mac", isOnline: true)))
        for _ in 0..<200 where !controller.phase.isConnected { await Task.yield() }
        let sync = WorkspaceSync(deviceID: "d", deviceName: "iPhone")
        await sync.bind(try await AgentChatsLiveTests.daemon(seen).openChannel(service: "daemon", args: [:]), macID: "m",
                       owner: MockMacLink())
        let hub = AcpmuxHub()
        await hub.bind(try await Self.acpmux(seen, searches: searches).openChannel(service: "acpmux", args: [:]))
        hold.hub = hub
        #expect(hub.isReady)
        return LiveWorkspaceCreationBackend(sync: sync, link: controller, acpmux: hub)
    }

    @Test func aSearchIsAskedOfTheMacWithItsWordsAndScope() async throws {
        let seen = Seen()
        let backend = try await connected(seen, searches: true)
        #expect(backend.searchesAgentChats(on: "m"))
        let page = try await backend.agentChats(on: "m", matching: AgentChatSearch(query: "fix build", archived: false), cursor: nil)
        #expect(page.chats.map(\.id) == ["sess-a"])
        #expect(page.nextCursor == "k9")
        let request = try #require(seen.acpmuxCalls.last { $0.0 == "_acpmux/sessions" }).1
        #expect(request["query"] as? String == "fix build")
        #expect(request["archived"] as? Bool == false)
        // This Mac's top-level chats only: no page is spent on a peer's match the list drops.
        #expect(request["localOnly"] as? Bool == true)
        #expect(request["topLevelOnly"] as? Bool == true)
        #expect((request["limit"] as? NSNumber)?.intValue == LiveWorkspaceCreationBackend.chatPageSize)
        #expect(request["cursor"] == nil)

        // Archived with no words: the scope alone; the next page by its cursor.
        _ = try await backend.agentChats(on: "m", matching: AgentChatSearch(query: "", archived: true), cursor: "k9")
        let archived = try #require(seen.acpmuxCalls.last { $0.0 == "_acpmux/sessions" }).1
        #expect(archived["query"] == nil)
        #expect(archived["archived"] as? Bool == true)
        #expect(archived["cursor"] as? String == "k9")
    }

    /// A Mac that searches and is unreachable for now (asleep, a redial: its list is not bound) still
    /// searches: the ask is an interruption the list rides out and asks again, never the phone's
    /// filter of the rows it holds, which said "No Results" for a Mac that was only asleep, and
    /// never a "Not connected" alert over the list (pair 1 over a real link, 2026-12-03).
    @Test func aSearchingMacThatIsUnreachableIsStillAskedAndSaysItIsReconnecting() async throws {
        let seen = Seen()
        let backend = try await connected(seen, searches: true)
        await backend.sync.unbind()
        #expect(!backend.canListAgentChats(on: "m"))
        #expect(backend.searchesAgentChats(on: "m"))
        await #expect(throws: ConnectionInterrupted.self) {
            _ = try await backend.agentChats(on: "m", matching: AgentChatSearch(query: "fix", archived: false), cursor: nil)
        }
        await #expect(throws: ConnectionInterrupted.self) {
            _ = try await backend.agentChats(on: "m", cursor: nil)
        }
        #expect(!seen.acpmuxCalls.contains { $0.0 == "_acpmux/sessions" })
        // Another Mac's search is never this backend's.
        #expect(!backend.searchesAgentChats(on: "other"))
    }

    @Test func aMacWithoutTheSearchIsNeverAskedForOne() async throws {
        let seen = Seen()
        let backend = try await connected(seen, searches: false)
        #expect(backend.canListAgentChats(on: "m"))
        #expect(!backend.searchesAgentChats(on: "m"))
    }

    /// A chat sits in the same scope in the list as in the Mac's search: the phone reads an
    /// `archived` tag as acpmux's `summary_archived` does (an expired, empty or "false" tag is not
    /// archived), so a chat the Mac's Chats search returns is not dropped as archived here.
    @Test func archivedReadsAsTheMacsSearchReadsIt() throws {
        func summary(_ tags: String, flag: String = "") throws -> JSONValue {
            let text = #"{"sessionId":"s","harness":"claude""# + flag + #","tags":"# + tags + "}"
            return try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
        }
        let now = Date(timeIntervalSince1970: 2_000)
        let archived: [(String, Bool)] = [
            (#"{}"#, false),
            (#"{"archived":"1699"}"#, true),
            (#"{"archived":{"value":"1699"}}"#, true),
            (#"{"archived":{"value":"1699","expires_at":3000000}}"#, true),
            (#"{"archived":{"value":"1699","expires_at":1000000}}"#, false),
            (#"{"archived":{"value":"1699","expires_at":2000000}}"#, false),
            (#"{"archived":""}"#, false),
            (#"{"archived":"false"}"#, false),
            (#"{"archived":{"value":"false"}}"#, false),
            (#"{"archived":null}"#, false),
            (#"{"archived":true}"#, true),
            (#"{"archived":false}"#, false),
            (#"{"archived":{}}"#, true),
        ]
        for (tags, expected) in archived {
            #expect(AcpmuxSession.isArchived(try summary(tags), now: now) == expected, "\(tags)")
        }
        #expect(AcpmuxSession.isArchived(try summary("{}", flag: #","archived":true"#), now: now))
        #expect(LiveWorkspaceCreationBackend.listing(try summary(#"{"archived":"false"}"#))?.archived == false)
        // A live change to the chat reads it the same way, so it does not move to Archived.
        #expect(AcpmuxSession(try summary(#"{"archived":"false"}"#))?.archived == false)
        #expect(AcpmuxSession(try summary(#"{"archived":"1699"}"#))?.archived == true)
    }
}
