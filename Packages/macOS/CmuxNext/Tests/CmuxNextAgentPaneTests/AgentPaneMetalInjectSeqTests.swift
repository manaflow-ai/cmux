@testable import CmuxNextAgentPane
import Foundation
import Testing

/// An injected record goes after the newest seq the chat holds, even one that drew nothing: the side learns it from
/// the feed (verify on 558bb23 r-tool: a usage update the Metal side drew nothing for left its newest seq behind, the
/// table turn's prompt and start were injected onto seqs the chat had, and both halves dropped them).
@Suite("Metal transcript inject seq")
struct AgentPaneMetalInjectSeqTests {
    @Test(.timeLimit(.minutes(1)))
    func aRecordThatDrawsNothingStillMovesTheNewestSeq() async throws {
        let (newests, sink) = AsyncStream.makeStream(of: Int.self)
        let feed = AgentPaneMetalFeed { _, newest in sink.yield(newest) }
        func frame(_ params: [String: Any]) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "method": "_acpmux/event",
                                                                         "params": params]), as: UTF8.self)
        }
        feed.take([try frame(["sessionId": "s1", "seq": 1, "dir": "mux", "kind": "user_message", "at": 1000.0,
                              "msg": ["text": "Hello"]])], session: "s1")
        // A record the transcript draws nothing for.
        feed.take([try frame(["sessionId": "s1", "seq": 2, "dir": "in", "kind": "usage_update", "at": 1001.0,
                              "msg": ["method": "session/update",
                                      "params": ["update": ["sessionUpdate": "usage_update", "used": 10]]]])],
                  session: "s1")
        var seen: [Int] = []
        for await newest in newests {
            seen.append(newest)
            if newest == 2 { break }
        }
        #expect(seen.last == 2)
    }
}
