import Foundation
import Testing
@testable import CmuxNextBridge
import CmuxNextUpdater

/// Large chats run in a renderer apart from the small chats' (AgentLargeChats): the size comes from acpmux's
/// `eventCount`, and the feature is on by default in NIGHTLY and DEV builds only.
@MainActor
@Suite struct AgentLargeChatsTests {
    @Test func aChatIsLargeFromTheThreshold() throws {
        let big = try #require(AgentChatDetail.of(summary: ["eventCount": AgentLargeChats.eventCount, "model": "m"]))
        let small = try #require(AgentChatDetail.of(summary: ["eventCount": AgentLargeChats.eventCount - 1, "model": "m"]))
        let old = try #require(AgentChatDetail.of(summary: ["model": "m"]))
        #expect(big.large)
        #expect(!small.large)
        #expect(!old.large)
    }

    @Test func onInNightlyAndDevOnly() {
        #expect(UpdateTrack.nightlyNext.runsLargeChatsApartByDefault)
        #expect(UpdateTrack.nightly.runsLargeChatsApartByDefault)
        #expect(UpdateTrack.development.runsLargeChatsApartByDefault)
        #expect(!UpdateTrack.stable.runsLargeChatsApartByDefault)
        #expect(!UpdateTrack.rc.runsLargeChatsApartByDefault)
        #expect(AgentLargeChats.isEnabled(defaultOn: false, env: ["CMUX_NEXT_LARGE_CHAT_RENDERERS": "1"]))
        #expect(!AgentLargeChats.isEnabled(defaultOn: true, env: ["CMUX_NEXT_LARGE_CHAT_RENDERERS": "0"]))
        #expect(AgentLargeChats.isEnabled(defaultOn: true, env: [:]))
    }

    @Test func aRestoredChatKnownLargeBeforeItsRow() throws {
        let defaults = try #require(UserDefaults(suiteName: "AgentLargeChatsTests-\(UUID().uuidString)"))
        defaults.set(["big"], forKey: AgentLargeChats.rememberedKey)
        let chats = AgentLargeChats(defaults: defaults, store: AgentTurnStateStore())
        #expect(chats.isLarge("big"))
        #expect(!chats.isLarge("small"))
    }
}
