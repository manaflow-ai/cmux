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

    /// A chat on screen, as its source sees one: a reader of its events until `close()`.
    @MainActor final class Reader {
        let source: AcpmuxSessionSource
        private var task: Task<Void, Never>?
        init(_ hub: AcpmuxHub, _ id: String) {
            source = hub.source(sessionID: id, summary: OpenChatsToldTests.summary(id))
            let events = source.events()
            task = Task { for await _ in events {} }
        }
        func close() { task?.cancel(); task = nil }
    }

    @Test func theMacHearsEachChangeOfTheOpenChats() async throws {
        let mac = Mac()
        let link = Self.link(mac)
        let hub = AcpmuxHub()
        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        // The link is up with no chat on it: nothing to say (the Mac holds none open).
        for _ in 0..<300 { await Task.yield() }
        #expect(mac.told.isEmpty)

        // A chat opens: named at once.
        let one = Reader(hub, "s1")
        await settle { mac.told.last == ["s1"] }
        #expect(mac.told.last == ["s1"])

        // A second beside it (iPad, the Duo's inner screen): both.
        let two = Reader(hub, "s2")
        await settle { mac.told.last == ["s1", "s2"] }
        #expect(mac.told.last == ["s1", "s2"])

        // A second reader of the first (its chat drawn twice) changes nothing, and one of the two leaving neither.
        let again = Reader(hub, "s1")
        for _ in 0..<300 { await Task.yield() }
        again.close()
        for _ in 0..<300 { await Task.yield() }
        #expect(mac.told.last == ["s1", "s2"])

        // The first closes: only the second stays open.
        one.close()
        await settle { mac.told.last == ["s2"] }
        #expect(mac.told.last == ["s2"])

        // Back on the list: none.
        two.close()
        await settle { mac.told.last == [] && mac.told.count >= 4 }
        #expect(mac.told.last == [])
        // Each change once, in order, and nothing told twice in a row.
        #expect(mac.told == [["s1"], ["s1", "s2"], ["s2"], []], "\(mac.told)")
        withExtendedLifetime((hub, one, two, again)) {}
    }

    /// A link that comes up again with a chat on it (a reconnect): the new channel hears which
    /// chats are open, since the Mac's side starts over with each channel.
    @Test func aNewLinkWithAnOpenChatHearsItAgain() async throws {
        let mac = Mac()
        let link = Self.link(mac)
        let hub = AcpmuxHub()
        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        let one = Reader(hub, "s1")
        await settle { mac.told.last == ["s1"] }
        #expect(mac.told == [["s1"]])
        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        await settle { mac.told.count >= 2 }
        #expect(mac.told == [["s1"], ["s1"]])
        withExtendedLifetime((hub, one)) {}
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
        #expect(!store.turns.isEmpty)
        #expect(hub.isReady)
        #expect(mac.told.last == ["s1"])
        withExtendedLifetime(hub) {}
    }
}
