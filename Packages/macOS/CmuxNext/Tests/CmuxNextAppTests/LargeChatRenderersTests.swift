import Foundation
import Testing
import CmuxNextBridge
import CmuxNextUpdater
@testable import CmuxNextApp

/// Large chats run in a renderer apart from the small chats' (LargeChatRenderers): the size comes from acpmux's
/// `eventCount`, and the feature is on by default in NIGHTLY and DEV builds only.
@MainActor
@Suite struct LargeChatRenderersTests {
    @Test func aChatIsLargeFromTheThreshold() throws {
        let big = try #require(AgentChatDetail.of(summary: ["eventCount": AgentChatDetail.largeEventCount, "model": "m"]))
        let small = try #require(AgentChatDetail.of(summary: ["eventCount": AgentChatDetail.largeEventCount - 1, "model": "m"]))
        let old = try #require(AgentChatDetail.of(summary: ["model": "m"]))
        #expect(big.large)
        #expect(!small.large)
        #expect(!old.large)
    }

    @Test func onInNightlyAndDevOnly() {
        #expect(LargeChatRenderers.isEnabled(track: .nightlyNext, env: [:]))
        #expect(LargeChatRenderers.isEnabled(track: .nightly, env: [:]))
        #expect(LargeChatRenderers.isEnabled(track: .development, env: [:]))
        #expect(!LargeChatRenderers.isEnabled(track: .stable, env: [:]))
        #expect(!LargeChatRenderers.isEnabled(track: .rc, env: [:]))
        #expect(LargeChatRenderers.isEnabled(track: .stable, env: ["CMUX_NEXT_LARGE_CHAT_RENDERERS": "1"]))
        #expect(!LargeChatRenderers.isEnabled(track: .nightlyNext, env: ["CMUX_NEXT_LARGE_CHAT_RENDERERS": "0"]))
    }
}
