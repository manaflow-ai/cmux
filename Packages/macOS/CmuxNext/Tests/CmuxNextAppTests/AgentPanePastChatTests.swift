import CmuxNextAgentLanes
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import Foundation
import Testing

/// Open Chat on a chat that cannot resume here (cx-khns1): its folder is gone, or acpmux plans a
/// terminal or a read-only transcript. The fresh chat that opens names the chat, and its page's
/// handshake carries the chat's past turns, read through the daemon, until it has a session.
@MainActor @Suite(.serialized)
struct AgentPanePastChatTests {
    private struct Host: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { .mock }
    }

    @MainActor private final class Asked {
        var keys: [String] = []
    }

    private static let key = "codex:0199a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b"
    private static let subject = ChatOpenSubject(title: "Fix the build", harness: "codex", sessionID: nil, cwd: "/tmp", key: key)

    /// The page's handshake carries the past turns of the seed's chat, on every reload while the
    /// chat has no session; a chat with a session reads none.
    @Test func theHandshakeCarriesThePastUntilTheChatHasASession() async throws {
        let asked = Asked()
        AgentPanePastTurn.reader = { chat in
            asked.keys.append(chat)
            return [AgentPanePastTurn(prompt: "Fix the build", answer: "Fixed: a missing import.", promptAt: 1, answerAt: 2)]
        }
        defer { AgentPanePastTurn.reader = nil }
        let model = AgentPaneModel(host: Host(), seed: AgentPaneSeedSource(AgentPaneSeed(cwd: "/tmp", pastChat: Self.key)))
        for _ in 0..<2 {
            let reply = await model.respond(to: AgentPaneRequest(body: ["method": "ready"]))
            let result = try #require(reply["value"] as? [String: Any], "\(reply)")
            let turns = try #require(result["pastTurns"] as? [[String: Any]], "\(result)")
            #expect(turns.first?["prompt"] as? String == "Fix the build")
            #expect(turns.first?["answer"] as? String == "Fixed: a missing import.")
        }
        #expect(asked.keys == [Self.key, Self.key])

        let started = AgentPaneModel(host: Host(), sessionId: "s1",
                                     seed: AgentPaneSeedSource(AgentPaneSeed(cwd: "/tmp", pastChat: Self.key)))
        let reply = await started.respond(to: AgentPaneRequest(body: ["method": "ready"]))
        #expect((reply["value"] as? [String: Any])?["pastTurns"] == nil)
        #expect(asked.keys.count == 2)
    }
}
