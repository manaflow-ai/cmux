#if os(iOS)
import Foundation
import Testing
@testable import CmuxMobileAgentChat

/// The Jump to Turn bar's count: a one-turn chat reads "1 turn", not "1 turns".
@MainActor
@Suite struct ChatTurnBarLabelTests {
    @Test func countsUseTheSingularForOne() {
        #expect(ChatTurnBar.label(count: 1, position: nil, bookmarkedOnly: false) == "1 turn")
        #expect(ChatTurnBar.label(count: 3, position: nil, bookmarkedOnly: false) == "3 turns")
        #expect(ChatTurnBar.label(count: 1, position: nil, bookmarkedOnly: true) == "1 bookmarked")
        #expect(ChatTurnBar.label(count: 0, position: nil, bookmarkedOnly: true) == "No bookmarked prompts")
    }

    @Test func aPositionShowsTurnOf() {
        #expect(ChatTurnBar.label(count: 4, position: 1, bookmarkedOnly: false) == "Turn 2 of 4")
        #expect(ChatTurnBar.label(count: 4, position: 9, bookmarkedOnly: false) == "4 turns")
    }
}
#endif
