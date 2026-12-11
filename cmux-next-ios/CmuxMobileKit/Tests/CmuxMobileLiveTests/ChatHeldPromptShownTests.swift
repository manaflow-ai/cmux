import CmuxMobileAgentChat
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// I62, the video of 2026-12-04: a message sent while the Mac's agents channel came back showed
/// "Starting Codex…" for half a second, then vanished behind "Connecting to Aziz's Mac Studio…"
/// for about 6 s, then came back with "Working". The chat the phone started was rebuilt on the
/// session's own source, which held the message for the link but drew nothing of it.
///
/// A message sent while the link is down shows at once as the chat's turn ("Waiting for <Mac>…"),
/// in every chat built on the source meanwhile, until the Mac's record of it takes its place in
/// the same change. Stop, or a link that stays down past the window, gives it back to the composer.
@MainActor
@Suite struct ChatHeldPromptShownTests {
    /// The fake acpmux: the prompts it ran, each answered with its `user_message` record.
    final class Mac: @unchecked Sendable {
        private let lock = NSLock()
        private var _prompts: [(text: String, promptID: String)] = []
        var prompts: [(text: String, promptID: String)] { lock.withLock { _prompts } }
        func prompted(_ text: String, _ id: String) -> Int {
            lock.withLock {
                _prompts.append((text, id))
                return _prompts.count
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
                return [reply(#"{"protocolVersion":1,"_meta":{"acpmux":{"fullAccess":true}}}"#)]
            case "_acpmux/watch":
                return [reply(#"{"sessions":[{"sessionId":"s1","name":"lane","harness":"codex","cwd":"/tmp/w","status":"idle"}]}"#)]
            case "_acpmux/attach":
                return [reply(#"{"session":{"sessionId":"s1","status":"idle","pending":[]},"hasMore":false,"lastSeq":0,"events":[]}"#)]
            case "session/prompt":
                let params = object["params"] as? [String: Any]
                let text = ((params?["prompt"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
                let meta = (params?["_meta"] as? [String: Any])?["acpmux"] as? [String: Any]
                let promptID = meta?["promptId"] as? String ?? ""
                let n = mac.prompted(text, promptID)
                // acpmux records the message under its own turn id, then the turn starts.
                let record = Data(#"{"jsonrpc":"2.0","method":"_acpmux/event","params":{"sessionId":"s1","seq":\#(n * 2),"at":1700000000000,"dir":"mux","kind":"user_message","msg":{"text":"\#(text)","promptId":"\#(promptID)","turnId":"t\#(n)"}}}"#.utf8)
                let started = Data(#"{"jsonrpc":"2.0","method":"_acpmux/event","params":{"sessionId":"s1","seq":\#(n * 2 + 1),"at":1700000000001,"dir":"mux","kind":"turn_started","msg":{"turnId":"t\#(n)"}}}"#.utf8)
                return [record, started]
            default:
                return [reply("{}")]
            }
        }
    }

    static let summary = AgentSessionSummary(id: "s1", name: "lane", harness: "codex", agentName: "Codex",
                                             cwd: "/tmp/w", workspaceTitle: "w", macName: "mini")

    func openChat(_ mac: Mac) async throws -> (AcpmuxHub, MockMacLink, AcpmuxSessionSource, AgentChatStore) {
        let link = Self.link(mac)
        let hub = AcpmuxHub()
        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        #expect(hub.isReady)
        let source = hub.source(sessionID: "s1", summary: Self.summary)
        let store = AgentChatStore(source: source)
        for _ in 0..<200 { await Task.yield() }
        return (hub, link, source, store)
    }

    func settle(_ until: () -> Bool) async {
        for _ in 0..<2000 where !until() { await Task.yield() }
    }

    func heldTurnID(_ store: AgentChatStore) -> String? { store.turns.last.map(\.id).flatMap { $0.hasPrefix("held-") ? $0 : nil } }

    @Test func aMessageSentWhileAgentsAreDownShowsAtOnceInEveryChatUntilTheMacRecordsIt() async throws {
        let mac = Mac()
        let (hub, link, source, store) = try await openChat(mac)
        defer { withExtendedLifetime(hub) {} }
        await hub.bind(nil) // the agents channel drops (the Mac app restarted its agents)
        store.send(prompt: "fix the build")
        await settle { !store.turns.isEmpty }
        // At once, in the transcript: the message and what it waits for. No notice, no draft back.
        #expect(store.turns.map(\.prompt) == ["fix the build"])
        let held = try #require(heldTurnID(store))
        #expect(store.startLabels[held] == "Waiting for mini…")
        #expect(store.isRunning, "the composer offers Stop, as for any running turn")
        #expect(store.clientError == nil)
        #expect(store.returnedDraft == nil)

        // The chat is rebuilt on the same source meanwhile (I51's start hands over to it): the new
        // store opens on the message, not on "Connecting to mini…" with the message gone.
        let rebuilt = AgentChatStore(source: source)
        await settle { !rebuilt.turns.isEmpty }
        #expect(rebuilt.turns.map(\.prompt) == ["fix the build"])
        #expect(rebuilt.hasTurns, "the transcript shows, not the loading state")
        #expect(rebuilt.startLabels[held] == "Waiting for mini…")

        // The channel comes back: the message goes once, and the Mac's record takes its place.
        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        await settle { rebuilt.turns.first?.id == "t1" && store.turns.first?.id == "t1" }
        for _ in 0..<100 { await Task.yield() }
        #expect(mac.prompts.map(\.text) == ["fix the build"], "sent once")
        for chat in [store, rebuilt] {
            #expect(chat.turns.map(\.id) == ["t1"], "one turn, the Mac's, never the shown one beside it")
            #expect(chat.turns.map(\.prompt) == ["fix the build"])
            #expect(chat.startLabels.isEmpty)
            #expect(chat.clientError == nil)
            #expect(chat.returnedDraft == nil)
        }
        #expect(source.shown.isEmpty)
    }

    @Test func stopOnAWaitingMessageGivesItBackAndSendsNothing() async throws {
        let mac = Mac()
        let (hub, link, source, store) = try await openChat(mac)
        defer { withExtendedLifetime(hub) {} }
        await hub.bind(nil)
        store.send(prompt: "deploy it")
        // The store reads the source's events on its own task: wait for it to show the turn too.
        await settle { source.heldPrompts.count == 1 && store.isRunning }
        #expect(store.isRunning)
        store.cancel()
        await settle { store.returnedDraft != nil }
        #expect(store.turns.isEmpty, "the message leaves the transcript: it never ran")
        #expect(store.returnedDraft?.text == "deploy it")
        #expect(store.clientError == "mini is offline. Not sent.")
        #expect(source.heldPrompts.isEmpty)
        #expect(source.shown.isEmpty)

        // The Mac comes back later: the stopped message is not sent behind the person's back.
        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        for _ in 0..<300 { await Task.yield() }
        #expect(mac.prompts.isEmpty)
    }

    @Test func aMessageHeldPastTheWindowLeavesTheTranscriptAndComesBack() async throws {
        let mac = Mac()
        let (hub, link, source, store) = try await openChat(mac)
        defer { withExtendedLifetime(hub) {} }
        source.heldPromptWindow = .milliseconds(50)
        await hub.bind(nil)
        store.send(prompt: "run the tests")
        await settle { !store.turns.isEmpty }
        #expect(store.turns.map(\.prompt) == ["run the tests"])
        try await Task.sleep(for: .milliseconds(150)) // test: past the shortened window
        await settle { store.returnedDraft != nil }
        #expect(store.turns.isEmpty)
        #expect(store.returnedDraft?.text == "run the tests")
        #expect(store.clientError?.hasPrefix("Not sent: mini was unreachable for more than") == true)
        #expect(source.shown.isEmpty)

        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        for _ in 0..<300 { await Task.yield() }
        #expect(mac.prompts.isEmpty)
    }

    /// The proof video's dark pass: the link was already back when I51's start handed the first
    /// message to the session's source, before that source's attach caught up. A chat this phone
    /// just started has no records yet, so the message shows at once there too, and the rebuilt
    /// chat opens on it, not on "Connecting to…".
    @Test func aMessageSentToAChatThisPhoneJustStartedShowsBeforeItsAttach() async throws {
        let mac = Mac()
        let link = Self.link(mac)
        let hub = AcpmuxHub()
        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        #expect(hub.isReady)
        hub.noteStartedHere("s1")
        let source = hub.source(sessionID: "s1", summary: Self.summary)
        source.send(.prompt(text: "go", attachments: [], steer: false, promptID: "p-go", resend: false))
        #expect(source.shown.map(\.promptID) == ["p-go"], "shown before the attach, not after it")
        let rebuilt = AgentChatStore(source: source)
        await settle { !rebuilt.turns.isEmpty }
        #expect(rebuilt.turns.map(\.prompt) == ["go"], "the rebuilt chat opens on the message")
        await settle { rebuilt.turns.first?.id == "t1" }
        for _ in 0..<100 { await Task.yield() }
        #expect(rebuilt.turns.map(\.id) == ["t1"], "the Mac's record takes its place")
        #expect(mac.prompts.map(\.text) == ["go"])
        #expect(source.shown.isEmpty)
    }

    /// Since 2026-12-11 a message on a live link shows at once too (`ChatInstantSendTests`); the
    /// Mac's record still takes its place, and nothing stays shown beside it.
    @Test func aMessageSentWhileTheLinkIsUpEndsAsTheMacsRecordAlone() async throws {
        let mac = Mac()
        let (hub, _, source, store) = try await openChat(mac)
        defer { withExtendedLifetime(hub) {} }
        store.send(prompt: "live")
        await settle { store.turns.first?.id == "t1" }
        #expect(store.turns.map(\.id) == ["t1"])
        #expect(source.shown.isEmpty, "the Mac's record took the shown message's place")
    }
}
