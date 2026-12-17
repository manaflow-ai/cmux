import CmuxMobileAgentChat
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

@MainActor
@Suite(.timeLimit(.minutes(1))) struct AcpmuxPendingCatchUpPageTests {
    static let summary = AgentSessionSummary(
        id: "s1", name: "Cached", harness: "fake", agentName: "Fake", cwd: "/tmp/w",
        workspaceTitle: "w", macName: "mini")

    static let page: JSONValue = {
        let text = #"{"session":{"sessionId":"s1","status":"idle","pending":[]},"hasMore":false,"lastSeq":5,"events":[{"sessionId":"s1","seq":1,"at":1,"dir":"mux","kind":"user_message","msg":{"text":"cached prompt","promptId":"p0","turnId":"t0"}},{"sessionId":"s1","seq":2,"at":2,"dir":"mux","kind":"turn_started","msg":{"turnId":"t0"}},{"sessionId":"s1","seq":3,"at":3,"dir":"in","kind":"agent_message_chunk","msg":{"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"cached answer"}}}}},{"sessionId":"s1","seq":4,"at":4,"dir":"mux","kind":"turn_result","msg":{"status":"completed","turnId":"t0"}}]}"#
        return try! JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }()

    static func link() -> MockMacLink {
        MockMacLink { _, data in
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = object["method"] as? String else { return [] }
            let id = object["id"].map { "\($0)" } ?? "null"
            func reply(_ result: String) -> Data {
                Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8)
            }
            switch method {
            case "initialize":
                return [reply(#"{"protocolVersion":1}"#)]
            case "_acpmux/watch":
                return [reply(#"{"sessions":[{"sessionId":"s1","name":"Cached","harness":"fake","cwd":"/tmp/w","status":"idle"}]}"#)]
            case "_acpmux/attach":
                return [reply(#"{"session":{"sessionId":"s1","status":"idle","pending":[]},"hasMore":false,"events":[]}"#)]
            default:
                return [reply("{}")]
            }
        }
    }

    static func waitUntil(_ done: @escaping () -> Bool) async {
        while !done(), !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func offlineSourceConsumesRetainedPageAfterBind() async throws {
        let hub = AcpmuxHub()
        _ = await hub.applyCatchUp(chatList: nil, pages: [(sessionID: "s1", result: Self.page)])
        let source = hub.source(sessionID: "s1", summary: Self.summary)
        let store = AgentChatStore(source: source)

        #expect(!hub.isReady)
        #expect(source.isOffline)
        #expect(store.turns.isEmpty)

        await hub.bind(try await Self.link().openChannel(service: "acpmux", args: [:]))
        await Self.waitUntil { store.turns.first?.answerMarkdown == "cached answer" }

        #expect(hub.isReady)
        #expect(!source.isOffline)
        #expect(store.hasTurns)
        #expect(store.turns.count == 1)
        #expect(store.turns.first?.prompt == "cached prompt")
        #expect(store.turns.first?.answerMarkdown == "cached answer")
    }

    @Test func bindNilInvalidatesStalePendingPage() async throws {
        let hub = AcpmuxHub()
        _ = await hub.applyCatchUp(chatList: nil, pages: [(sessionID: "s1", result: Self.page)])
        await hub.bind(nil)

        #expect(!hub.isReady)

        let source = hub.source(sessionID: "s1", summary: Self.summary)
        let store = AgentChatStore(source: source)
        await hub.bind(try await Self.link().openChannel(service: "acpmux", args: [:]))
        await Self.waitUntil { hub.isReady }

        #expect(store.turns.isEmpty)
        #expect(!store.hasTurns)
    }
}
