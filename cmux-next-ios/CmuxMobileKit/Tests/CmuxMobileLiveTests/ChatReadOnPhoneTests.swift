import CmuxMobileAgentChat
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// A chat read on the phone counts as read on the Mac: while the person reads it (the chat on
/// screen, the app active, the view at its newest row), the phone tells the Mac's acpmux
/// `_acpmux/seen {sessionId, seq}` through the newest record it shows, as the Mac's own page
/// does. The Mac then draws no "new since" line for what the person already read on the phone.
@MainActor
@Suite struct ChatReadOnPhoneTests {
    /// The fake acpmux: the `_acpmux/seen` calls it got (sessionId, seq).
    final class Mac: @unchecked Sendable {
        private let lock = NSLock()
        private var _seen: [(session: String, seq: Int)] = []
        var seen: [(session: String, seq: Int)] { lock.withLock { _seen } }
        func saw(_ session: String, _ seq: Int) { lock.withLock { _seen.append((session, seq)) } }
    }

    nonisolated static func link(_ mac: Mac) -> MockMacLink {
        MockMacLink { _, data in
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = object["method"] as? String else { return [] }
            let id = object["id"].map { "\($0)" } ?? "null"
            func reply(_ result: String) -> Data { Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8) }
            switch method {
            case "initialize": return [reply(#"{"protocolVersion":1}"#)]
            case "_acpmux/watch": return [reply(#"{"sessions":[{"sessionId":"s1","name":"Fix","harness":"fake","cwd":"/tmp/w","status":"idle"}]}"#)]
            case "_acpmux/attach":
                return [
                    reply(#"{"session":{"sessionId":"s1","status":"idle","pending":[]},"hasMore":false,"lastSeq":3,"events":[{"sessionId":"s1","seq":1,"at":1,"dir":"mux","kind":"user_message","msg":{"text":"hi","promptId":"p","turnId":"t"}},{"sessionId":"s1","seq":2,"at":2,"dir":"mux","kind":"turn_started","msg":{"turnId":"t"}},{"sessionId":"s1","seq":3,"at":3,"dir":"in","kind":"agent_message_chunk","msg":{"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"hello"}}}}}]}"#),
                    Data(#"{"jsonrpc":"2.0","method":"_acpmux/event","params":{"sessionId":"s1","seq":4,"at":4,"dir":"in","kind":"agent_message_chunk","msg":{"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":" there"}}}}}}"#.utf8),
                ]
            case "_acpmux/seen":
                let params = object["params"] as? [String: Any]
                let seq = (params?["seq"] as? NSNumber)?.intValue ?? -1
                mac.saw(params?["sessionId"] as? String ?? "", seq)
                return [reply(#"{"readThrough":\#(seq)}"#)]
            default:
                return [reply("{}")]
            }
        }
    }

    static let summary = AgentSessionSummary(id: "s1", name: "Fix", harness: "fake", agentName: "Fake",
                                             cwd: "/tmp/w", workspaceTitle: "w", macName: "mini")

    func settle(_ until: () -> Bool) async {
        for _ in 0..<2000 where !until() { await Task.yield() }
    }

    @Test func readingTheChatOnThePhoneTellsTheMacItWasSeen() async throws {
        let mac = Mac()
        let link = Self.link(mac)
        let hub = AcpmuxHub()
        defer { withExtendedLifetime(hub) {} }
        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        let store = AgentChatStore(source: hub.source(sessionID: "s1", summary: Self.summary))
        await settle { store.turns.first?.answerMarkdown == "hello there" }
        #expect(store.turns.first?.answerMarkdown == "hello there")

        // Open but not read (the app in the background, or the person scrolled up): nothing seen.
        for _ in 0..<300 { await Task.yield() }
        #expect(mac.seen.isEmpty, "a chat the person does not read is not marked seen")

        // The person reads it: the Mac hears the newest record the phone shows.
        store.reading = true
        await settle { !mac.seen.isEmpty }
        #expect(mac.seen.map(\.session) == ["s1"])
        #expect(mac.seen.map(\.seq) == [4])

        // Still reading with nothing new: no second call.
        store.reading = false
        store.reading = true
        for _ in 0..<300 { await Task.yield() }
        #expect(mac.seen.count == 1, "the same seq is told once")
    }
}
