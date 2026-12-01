import CmuxNextPages
import CmuxNextSettings
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// The shared page host's chat tails stay in ``JSONValue``: the tail is the chat's whole last read,
/// and walking it into Foundation and back on the main actor (`AgentPageProvider.tail`) hung the
/// app 26 s (cmuxterm-hq#19028). The answers are the ones the Foundation path gave.
@Suite(.serialized)
@MainActor
struct ChatTailJSONPathTests {
    private static func reset() {
        AgentPaneTailCache.shared.clear()
        AgentPaneTailCache.shared.resume()
    }

    private static func page(_ count: Int, mark: String = "a") -> JSONValue {
        JSONValue(foundation: ChatTailCacheTests.tail(count, mark: mark))!
    }

    @Test func aBridgedMemberThatIsNotJSONLeavesTheTailItsOwn() throws {
        Self.reset()
        defer { Self.reset() }
        let params: [String: Any] = ["sessionId": "s-4", "tail": ChatTailCacheTests.tail(3), "stray": Date()]
        _ = ChatTailCacheTests.value(AgentPaneTailCache.reply(to: "chat.tail", params: params))
        #expect(AgentPaneTailCache.shared.tail(for: "s-4") == Self.page(3))
        let read = AgentPaneTailCache.reply(to: "chat.tail.get", params: ["sessionId": "s-4", "stray": Date()])
        #expect(ChatTailCacheTests.seqs(ChatTailCacheTests.value(read)) == [1, 2, 3])
    }
}
