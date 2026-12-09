@testable import CmuxMobileAgentChat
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
        private var _onFirstSeen: [Data] = []
        /// The agent writes one more record during every `_acpmux/seen` (a chat that keeps streaming).
        private var streamSeq: Int?
        /// The Mac refuses `_acpmux/seen` (it answers with an error).
        let refuses: Bool
        /// The surfaces its `initialize` lists (nil: none listed, as an older acpmux).
        let capabilities: [String]?
        init(refuses: Bool = false, newRecordDuringFirstSeen: Bool = false, capabilities: [String]? = nil,
             newRecordDuringEverySeen: Bool = false) {
            self.refuses = refuses
            self.capabilities = capabilities
            if newRecordDuringEverySeen { streamSeq = 4 }
            if newRecordDuringFirstSeen {
                _onFirstSeen = [Data(#"{"jsonrpc":"2.0","method":"_acpmux/event","params":{"sessionId":"s1","seq":5,"at":5,"dir":"in","kind":"agent_message_chunk","msg":{"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"!"}}}}}}"#.utf8)]
            }
        }
        var seen: [(session: String, seq: Int)] { lock.withLock { _seen } }
        /// Records the call; returns the records the agent wrote while it was on its way.
        func saw(_ session: String, _ seq: Int) -> [Data] {
            lock.withLock {
                _seen.append((session, seq))
                defer { _onFirstSeen = [] }
                if let last = streamSeq, _seen.count < 50 {
                    streamSeq = last + 1
                    return [Data(#"{"jsonrpc":"2.0","method":"_acpmux/event","params":{"sessionId":"s1","seq":\#(last + 1),"at":\#(last + 1),"dir":"in","kind":"agent_message_chunk","msg":{"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"."}}}}}}"#.utf8)]
                }
                return _onFirstSeen
            }
        }
    }

    nonisolated static func link(_ mac: Mac) -> MockMacLink {
        MockMacLink { _, data in
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = object["method"] as? String else { return [] }
            let id = object["id"].map { "\($0)" } ?? "null"
            func reply(_ result: String) -> Data { Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8) }
            switch method {
            case "initialize":
                guard let caps = mac.capabilities,
                      let list = try? JSONSerialization.data(withJSONObject: caps) else { return [reply(#"{"protocolVersion":1}"#)] }
                return [reply(#"{"protocolVersion":1,"_meta":{"acpmux":{"capabilities":\#(String(decoding: list, as: UTF8.self))}}}"#)]
            case "_acpmux/watch": return [reply(#"{"sessions":[{"sessionId":"s1","name":"Fix","harness":"fake","cwd":"/tmp/w","status":"idle"}]}"#)]
            case "_acpmux/attach":
                return [
                    reply(#"{"session":{"sessionId":"s1","status":"idle","pending":[]},"hasMore":false,"lastSeq":3,"events":[{"sessionId":"s1","seq":1,"at":1,"dir":"mux","kind":"user_message","msg":{"text":"hi","promptId":"p","turnId":"t"}},{"sessionId":"s1","seq":2,"at":2,"dir":"mux","kind":"turn_started","msg":{"turnId":"t"}},{"sessionId":"s1","seq":3,"at":3,"dir":"in","kind":"agent_message_chunk","msg":{"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"hello"}}}}}]}"#),
                    Data(#"{"jsonrpc":"2.0","method":"_acpmux/event","params":{"sessionId":"s1","seq":4,"at":4,"dir":"in","kind":"agent_message_chunk","msg":{"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":" there"}}}}}}"#.utf8),
                ]
            case "_acpmux/seen":
                let params = object["params"] as? [String: Any]
                let seq = (params?["seq"] as? NSNumber)?.intValue ?? -1
                let meanwhile = mac.saw(params?["sessionId"] as? String ?? "", seq)
                if mac.refuses {
                    return meanwhile + [Data(#"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32000,"message":"unknown session"}}"#.utf8)]
                }
                return meanwhile + [reply(#"{"readThrough":\#(seq)}"#)]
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

    func openChat(_ mac: Mac) async throws -> (AcpmuxHub, AgentChatStore) {
        let (hub, _, store) = try await openChatWithLink(mac)
        return (hub, store)
    }

    func openChatWithLink(_ mac: Mac) async throws -> (AcpmuxHub, MockMacLink, AgentChatStore) {
        let link = Self.link(mac)
        let hub = AcpmuxHub()
        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        let store = AgentChatStore(source: hub.source(sessionID: "s1", summary: Self.summary))
        await settle { store.turns.first?.answerMarkdown == "hello there" }
        #expect(store.turns.first?.answerMarkdown == "hello there")
        return (hub, link, store)
    }

    @Test func readingTheChatOnThePhoneTellsTheMacItWasSeen() async throws {
        let mac = Mac()
        let (hub, store) = try await openChat(mac)
        defer { withExtendedLifetime(hub) {} }

        // Open but not read (the app in the background, or the person scrolled up): nothing seen.
        for _ in 0..<300 { await Task.yield() }
        #expect(mac.seen.isEmpty, "a chat the person does not read is not marked seen")

        // The person reads it: the Mac hears the newest record the phone shows.
        store.setReading(true, by: "view")
        #expect(store.reading)
        await settle { !mac.seen.isEmpty }
        #expect(mac.seen.map(\.session) == ["s1"])
        #expect(mac.seen.map(\.seq) == [4])

        // Still reading with nothing new: no second call.
        store.setReading(false, by: "view")
        store.setReading(true, by: "view")
        for _ in 0..<300 { await Task.yield() }
        #expect(mac.seen.count == 1, "the same seq is told once")
    }

    /// A record that arrives while the last `_acpmux/seen` is on its way is told after it, while
    /// the person still reads.
    @Test func aRecordReadWhileASeenIsOnItsWayGoesAfterIt() async throws {
        let mac = Mac(newRecordDuringFirstSeen: true)
        let (hub, store) = try await openChat(mac)
        defer { withExtendedLifetime(hub) {} }
        store.setReading(true, by: "view")
        await settle { mac.seen.count == 2 }
        #expect(mac.seen.map(\.seq) == [4, 5])
    }

    /// The person stops reading (scrolls up, leaves, the app goes to the background) while a
    /// `_acpmux/seen` is on its way: what arrives after that is not marked seen.
    @Test func recordsAfterThePersonStopsReadingAreNotSeen() async throws {
        let mac = Mac(newRecordDuringFirstSeen: true)
        let (hub, store) = try await openChat(mac)
        defer { withExtendedLifetime(hub) {} }
        store.setReading(true, by: "view")
        store.setReading(false, by: "view")
        await settle { store.turns.first?.answerMarkdown == "hello there!" }
        for _ in 0..<300 { await Task.yield() }
        #expect(store.turns.first?.answerMarkdown == "hello there!")
        #expect(mac.seen.map(\.seq) == [4], "seq 5 came after the person stopped reading")
    }

    /// The Mac refuses `_acpmux/seen`: the phone does not ask again for the same seq.
    @Test func aRefusalIsNotAskedAgain() async throws {
        let mac = Mac(refuses: true)
        let (hub, store) = try await openChat(mac)
        defer { withExtendedLifetime(hub) {} }
        store.setReading(true, by: "view")
        await settle { !mac.seen.isEmpty }
        for _ in 0..<300 { await Task.yield() }
        store.setReading(false, by: "view")
        store.setReading(true, by: "view")
        for _ in 0..<300 { await Task.yield() }
        #expect(mac.seen.map(\.seq) == [4])
    }

    /// Two views show one chat: it is read while either one reads it. A view that moves to
    /// another store stops reading the first one.
    @Test func readersAreCountedPerView() async throws {
        let mac = Mac()
        let (hub, store) = try await openChat(mac)
        defer { withExtendedLifetime(hub) {} }
        store.setReading(true, by: "window 1")
        store.setReading(true, by: "window 2")
        store.setReading(false, by: "window 2")
        #expect(store.reading, "window 1 still reads it")
        store.setReading(false, by: "window 1")
        #expect(!store.reading)

        let other = AgentChatStore(source: DisconnectedAgentSource(summary: Self.summary))
        let reader = ChatReader()
        reader.show(store, reading: true)
        #expect(store.reading)
        reader.show(other, reading: true)
        #expect(!store.reading, "the view moved to another chat")
        #expect(other.reading)
    }

    /// When a chat counts as read: on screen, the page the person looks at, the app active and
    /// the view at its newest row; a terminal's hidden chat face never.
    @Test func whenAChatCountsAsRead() {
        #expect(ChatReader.reads(onScreen: true, active: true, following: true, faceHidden: false, pageAway: false))
        #expect(!ChatReader.reads(onScreen: false, active: true, following: true, faceHidden: false, pageAway: false))
        #expect(!ChatReader.reads(onScreen: true, active: false, following: true, faceHidden: false, pageAway: false))
        #expect(!ChatReader.reads(onScreen: true, active: true, following: false, faceHidden: false, pageAway: false))
        #expect(!ChatReader.reads(onScreen: true, active: true, following: true, faceHidden: true, pageAway: false))
        #expect(!ChatReader.reads(onScreen: true, active: true, following: true, faceHidden: false, pageAway: true))
        #expect(!ChatReader.reads(onScreen: true, active: true, following: true, faceHidden: false, pageAway: false,
                                  covered: true), "a sheet or a file preview covers it")
    }

    /// The person reads while the link is down: nothing goes then, and the reattach when it comes
    /// back tells the Mac, with no new record and no other action.
    @Test func aReadWhileTheLinkIsDownIsToldWhenItComesBack() async throws {
        let mac = Mac()
        let (hub, link, store) = try await openChatWithLink(mac)
        defer { withExtendedLifetime(hub) {} }
        await hub.bind(nil)
        store.setReading(true, by: "view")
        for _ in 0..<300 { await Task.yield() }
        #expect(mac.seen.isEmpty, "nothing goes while the link is down")
        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        await settle { !mac.seen.isEmpty }
        #expect(mac.seen.map(\.seq) == [4])
    }

    /// The person read while the link was down, then stopped: nothing is told when it comes back.
    @Test func aReadOwedIsDroppedWhenThePersonStops() async throws {
        let mac = Mac()
        let (hub, link, store) = try await openChatWithLink(mac)
        defer { withExtendedLifetime(hub) {} }
        await hub.bind(nil)
        store.setReading(true, by: "view")
        store.setReading(false, by: "view")
        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        for _ in 0..<500 { await Task.yield() }
        #expect(mac.seen.isEmpty)
    }

    /// A Mac whose acpmux lists its surfaces without `read-through-v1` has no `_acpmux/seen`.
    @Test func aMacWithoutReadThroughIsNotAsked() async throws {
        let mac = Mac(capabilities: ["acpmux-v1"])
        let (hub, store) = try await openChat(mac)
        defer { withExtendedLifetime(hub) {} }
        store.setReading(true, by: "view")
        for _ in 0..<300 { await Task.yield() }
        #expect(mac.seen.isEmpty)
    }

    /// A Mac that refuses `_acpmux/seen` three times in a row is not asked again for this chat,
    /// however many records arrive.
    @Test func threeRefusalsStopTheAsking() async throws {
        let mac = Mac(refuses: true, capabilities: ["acpmux-v1", "read-through-v1"], newRecordDuringEverySeen: true)
        let (hub, store) = try await openChat(mac)
        defer { withExtendedLifetime(hub) {} }
        store.setReading(true, by: "view")
        await settle { mac.seen.count >= 3 }
        for _ in 0..<1000 { await Task.yield() }
        // The chat kept streaming (a record during each refused call), and the phone still read it.
        #expect(mac.seen.map(\.seq) == [4, 5, 6], "asked \(mac.seen.count) times")
    }
}
