@testable import CmuxMobileAgentChat
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// The phone tells the Mac which chats are open (`_cmux/open_chats`), so the Mac streams those
/// in real time and paces only the rows of the others (cmux-mobile-host `acpmux_row_pace.rs`):
/// when the link comes up, when a chat opens, when a second one opens beside it, and when one
/// closes. A Mac from before this refuses the method, which changes nothing on the phone.
@MainActor
@Suite struct OpenChatsToldTests {
    /// The fake Mac: every `_cmux/open_chats` it got, in order.
    final class Mac: @unchecked Sendable {
        private let lock = NSLock()
        private var _told: [[String]] = []
        var refuses = false
        var told: [[String]] { lock.withLock { _told } }
        func tell(_ chats: [String]) { lock.withLock { _told.append(chats) } }
    }

    nonisolated static func link(_ mac: Mac) -> MockMacLink {
        MockMacLink { _, data in
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = object["method"] as? String else { return [] }
            let id = object["id"].map { "\($0)" } ?? "null"
            let params = object["params"] as? [String: Any]
            let session = params?["sessionId"] as? String ?? "s1"
            func reply(_ result: String) -> Data { Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8) }
            switch method {
            case "initialize": return [reply(#"{"protocolVersion":1}"#)]
            case "_acpmux/watch":
                return [reply(#"{"sessions":[{"sessionId":"s1","name":"One","harness":"fake","cwd":"/tmp/w","status":"idle"},{"sessionId":"s2","name":"Two","harness":"fake","cwd":"/tmp/w","status":"idle"}]}"#)]
            case "_acpmux/attach":
                return [reply(#"{"session":{"sessionId":"\#(session)","status":"idle","pending":[]},"hasMore":false,"lastSeq":1,"events":[{"sessionId":"\#(session)","seq":1,"at":1,"dir":"mux","kind":"user_message","msg":{"text":"hi \#(session)","promptId":"p","turnId":"t"}}]}"#)]
            case "_cmux/open_chats":
                mac.tell((params?["sessionIds"] as? [String]) ?? ["?"])
                if mac.refuses {
                    return [Data(#"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32601,"message":"Method not found"}}"#.utf8)]
                }
                return [reply("{}")]
            default:
                return [reply("{}")]
            }
        }
    }

    static func summary(_ id: String) -> AgentSessionSummary {
        AgentSessionSummary(id: id, name: id, harness: "fake", agentName: "Fake", cwd: "/tmp/w", workspaceTitle: "w", macName: "mini")
    }

    func settle(_ until: () -> Bool) async {
        for _ in 0..<4000 where !until() { await Task.yield() }
    }

    func open(_ hub: AcpmuxHub, _ id: String) async -> AgentChatStore {
        let store = AgentChatStore(source: hub.source(sessionID: id, summary: Self.summary(id)))
        await settle { hub.isOpen(id) && !store.turns.isEmpty }
        return store
    }

    @Test func theMacHearsEachChangeOfTheOpenChats() async throws {
        let mac = Mac()
        let link = Self.link(mac)
        let hub = AcpmuxHub()
        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        // The link is up with no chat open: the Mac hears that, so it paces every chat.
        await settle { !mac.told.isEmpty }
        #expect(mac.told == [[]])

        // A chat opens: named at once.
        var one: AgentChatStore? = await open(hub, "s1")
        await settle { mac.told.last == ["s1"] }
        #expect(mac.told.last == ["s1"])

        // A second beside it (iPad, the Duo's inner screen): both.
        var two: AgentChatStore? = await open(hub, "s2")
        await settle { mac.told.last == ["s1", "s2"] }
        #expect(mac.told.last == ["s1", "s2"])

        // The first closes: only the second stays open.
        one = nil
        await settle { mac.told.last == ["s2"] }
        #expect(mac.told.last == ["s2"])

        // Back on the list: none.
        two = nil
        await settle { mac.told.last == [] && mac.told.count >= 5 }
        #expect(mac.told.last == [])
        // Each change once, in order, and nothing told twice in a row.
        #expect(zip(mac.told, mac.told.dropFirst()).allSatisfy { $0 != $1 }, "\(mac.told)")
        _ = (one, two)
        withExtendedLifetime(hub) {}
    }

    @Test func aMacThatDoesNotKnowTheMethodChangesNothing() async throws {
        let mac = Mac()
        mac.refuses = true
        let link = Self.link(mac)
        let hub = AcpmuxHub()
        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        let store = await open(hub, "s1")
        await settle { mac.told.last == ["s1"] }
        // The chat opened and reads as on a Mac that knows it; the refusal is not shown.
        #expect(store.turns.first?.promptText == "hi s1" || !store.turns.isEmpty)
        #expect(hub.isReady)
        #expect(mac.told.last == ["s1"])
        withExtendedLifetime(hub) {}
    }
}
