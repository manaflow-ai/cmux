@testable import CmuxNextAgentPane
import Testing

/// `agent.chat.memory` names each chat's process for every page engine: the WebKit WebContent pid
/// when the page has one, else the Chromium renderer's. Before, a Chromium chat always read null.
@Suite struct AgentChatMemoryPidTests {
    @Test func webKitPidWins() {
        #expect(AgentChatMemoryControl.pid(webKit: 41, chromium: 77) == 41)
    }

    @Test func chromiumChatNamesItsRenderer() {
        #expect(AgentChatMemoryControl.pid(webKit: 0, chromium: 77) == 77)
    }

    @Test func noLiveProcessIsNull() {
        #expect(AgentChatMemoryControl.pid(webKit: 0, chromium: nil) == nil)
        #expect(AgentChatMemoryControl.pid(webKit: 0, chromium: 0) == nil)
    }
}
