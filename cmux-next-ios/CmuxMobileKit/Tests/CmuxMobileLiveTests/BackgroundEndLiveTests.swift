@testable import CmuxMobileAgentChat
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// A background command's end that runs straight into an idle chat, live (the blocker on #75737,
/// seen on an ios-live pair on 2026-12-06): the source sent the end's prompt, then what it is, as
/// two changes, and the chat drew acpmux's notice as the person's own bubble, rising from the
/// composer, for 50 to 400 ms before the Mac's line replaced it. Each change a reader applies is
/// what a frame can show: none may draw acpmux's words as the person's message.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct BackgroundEndLiveTests {
    final class Quiet: AgentSessionSource {
        let summary = ChatOpenSnapshotLiveTests.summary
        func events() -> AsyncStream<AgentSessionEvent> { AsyncStream { $0.finish() } }
        func send(_ intent: AgentClientIntent) {}
    }

    /// acpmux with one finished turn and the agent idle.
    nonisolated static func idleAcpmux() -> MockMacLink {
        MockMacLink { _, data in
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = object["method"] as? String else { return [] }
            let id = object["id"].map { "\($0)" } ?? "null"
            func reply(_ result: String) -> Data { Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8) }
            switch method {
            case "initialize": return [reply(#"{"protocolVersion":1}"#)]
            case "_acpmux/watch": return [reply(#"{"sessions":[{"sessionId":"s1","name":"Fix","harness":"codex","cwd":"/tmp/w","status":"idle"}]}"#)]
            case "_acpmux/attach":
                let history = ChatOpenSnapshotLiveTests.turnRecords(0).joined(separator: ",")
                return [reply(#"{"session":{"sessionId":"s1","status":"idle","pending":[]},"hasMore":false,"events":[\#(history)]}"#)]
            default: return [reply("{}")]
            }
        }
    }

    /// acpmux's records as they come (hub/bg_notify.rs): a failed end, an exit 0 it cannot vouch
    /// for, another notice of acpmux's (its card), then the person's own message from the Mac.
    static let live = [
        #"{"sessionId":"s1","seq":10,"at":10,"dir":"mux","kind":"user_message","msg":{"turnId":"tf","promptId":"bg-done-bg-0ba105270c17","text":"[notice from acpmux · WARN] Background command finished: Run the unit tests (exit 2)\nTask bg-0ba105270c17: sleep 8; make test","_meta":{"provenance":{"kind":"notice","bgTaskId":"bg-0ba105270c17","bgTaskDescription":"Run the unit tests","notice":{"sender":"acpmux","severity":"warn","title":"Background command finished: Run the unit tests (exit 2)","outcome":"failed"}}}}}"#,
        #"{"sessionId":"s1","seq":11,"at":11,"dir":"mux","kind":"turn_result","msg":{"status":"completed","turnId":"tf"}}"#,
        #"{"sessionId":"s1","seq":12,"at":12,"dir":"mux","kind":"user_message","msg":{"turnId":"tu","promptId":"bg-done-bg-5e1f0c2a","text":"[notice from acpmux · WARN] Background command finished: Run the link bench (exit 0; this command's exit may not be its own)\nTask bg-5e1f0c2a: ./bench | tee bench.log","_meta":{"provenance":{"kind":"notice","bgTaskId":"bg-5e1f0c2a","bgTaskDescription":"Run the link bench","notice":{"sender":"acpmux","severity":"warn","title":"Background command finished: Run the link bench (exit 0; this command's exit may not be its own)","outcome":"unverified"}}}}}"#,
        #"{"sessionId":"s1","seq":13,"at":13,"dir":"mux","kind":"turn_result","msg":{"status":"completed","turnId":"tu"}}"#,
        #"{"sessionId":"s1","seq":14,"at":14,"dir":"mux","kind":"user_message","msg":{"turnId":"tn","promptId":"n-1","text":"[notice from acpmux] Lane merged","_meta":{"provenance":{"kind":"notice","notice":{"sender":"acpmux","severity":"info","title":"Lane merged"}}}}}"#,
        #"{"sessionId":"s1","seq":15,"at":15,"dir":"mux","kind":"turn_result","msg":{"status":"completed","turnId":"tn"}}"#,
        #"{"sessionId":"s1","seq":16,"at":16,"dir":"mux","kind":"user_message","msg":{"turnId":"tp","promptId":"p-mac","text":"now open the PR"}}"#,
    ]

    @Test func anEndIntoAnIdleChatNeverDrawsAsThePersonsMessage() async throws {
        let hub = AcpmuxHub()
        await hub.bind(try await Self.idleAcpmux().openChannel(service: "acpmux", args: [:]))
        let source = hub.source(sessionID: "s1", summary: ChatOpenSnapshotLiveTests.summary)
        // The hub's source registry is weak: keep both until the reader has every record.
        defer { withExtendedLifetime((hub, source)) {} }
        let (collected, task) = ChatOpenSnapshotLiveTests.collect(source.events())
        defer { task.cancel() }
        await ChatOpenSnapshotLiveTests.waitUntil {
            ChatOpenSnapshotLiveTests.userMessages(ChatOpenSnapshotLiveTests.flattened(collected.events)).contains("t0")
        }
        let caughtUp = collected.events.count
        for line in Self.live { source.receive(record: try JSONDecoder().decode(JSONValue.self, from: Data(line.utf8))) }
        // The person's own message comes by itself, last.
        await ChatOpenSnapshotLiveTests.waitUntil {
            ChatOpenSnapshotLiveTests.userMessages(Array(collected.events.dropFirst(caughtUp))).contains("tp")
        }

        // The chat applies what the reader got one change at a time, as the store does; each is a frame.
        let store = AgentChatStore(source: Quiet())
        for event in collected.events.prefix(caughtUp) { store.apply(event) }
        for event in collected.events.dropFirst(caughtUp) {
            store.apply(event)
            let bubbles = Self.bubbles(store)
            #expect(!bubbles.contains { $0.contains("[notice from acpmux") }, "a frame drew acpmux's notice as the person's message: \(bubbles)")
        }
        // The chat ends with the Mac's two lines, the notice's card and the person's message.
        #expect(store.turns.map(\.id) == ["t0", "tf", "tu", "tn", "tp"])
        #expect(store.turns.map(\.backgroundEnd) == [nil, AgentBackgroundEnd(task: "Run the unit tests", failed: true, exit: 2),
                                                     AgentBackgroundEnd(task: "Run the link bench", failed: false, unverified: true, exit: 0), nil, nil])
        #expect(store.turns.map { $0.incoming != nil } == [false, true, true, true, false])
        #expect(Self.bubbles(store) == ["prompt 0", "now open the PR"])
        // They came live: they arrive as new rows, not as a replay drawn in place.
        #expect(!store.lastChangeWasReplay)
        #expect(!store.isReplayed("tf") && !store.isReplayed("tu") && !store.isReplayed("tn"))
    }

    /// The person's message bubbles the chat draws now.
    static func bubbles(_ store: AgentChatStore) -> [String] {
        ChatTranscriptBuilder(diffs: ChatDiffCache()).build(turns: store.turns, pendingPermission: nil, askOpen: false,
                                                            permissionBarHidden: false, folds: { _ in nil })
            .flatMap(\.rows).compactMap { row in
                if case .prompt(let text, _, _, _) = row.kind { text } else { nil }
            }
    }
}
