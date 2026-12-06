#if os(iOS)
import Foundation
import Testing
@testable import CmuxMobileChief

/// The room the transcript keeps clear above the message field for the streaming reply's overlay
/// (`ChiefConversationContainer.liveRoom`).
@MainActor
@Suite struct ChiefLiveRoomTests {
    /// The screen built as its tab is first shown measured the empty overlay's view at a passing
    /// height: the rows rested that much too high and then slid down to the field (the Chief
    /// bench's open phases, 87 to 138 pt in the first frames).
    @Test func anOverlayThatDrawsNothingKeepsNoRoomWhateverItsViewMeasures() {
        #expect(ChiefConversationContainer.liveRoom(overlayHeight: 160, showsLive: false, viewHeight: 874) == 0)
        #expect(ChiefConversationContainer.liveRoom(overlayHeight: 0, showsLive: false, viewHeight: 874) == 0)
        #expect(ChiefConversationContainer.liveRoom(overlayHeight: 0, showsLive: true, viewHeight: 874) == 0)
    }

    @Test func aStreamingReplyKeepsItsHeightAndItsGapsClear() {
        // 18 pt from the field, less the 16.71 pt the last row rests above it anyway, and 6 pt
        // between the last row and the overlay.
        let room = ChiefConversationContainer.liveRoom(overlayHeight: 60, showsLive: true, viewHeight: 874)
        #expect(abs(room - 67.29) < 0.01)
    }

    @Test func theRoomStopsAtLessThanHalfTheScreen() {
        let room = ChiefConversationContainer.liveRoom(overlayHeight: 700, showsLive: true, viewHeight: 874)
        #expect(abs(room - 874 * 0.45) < 0.01)
    }
}
#endif
