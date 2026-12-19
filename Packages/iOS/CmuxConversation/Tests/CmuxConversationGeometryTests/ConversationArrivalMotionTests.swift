#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Testing
@testable import CmuxConversationGeometry

/// Live traffic moves only as far as the eye can follow. The Chief bench's bursts (fifty
/// messages a turn, twenty turns) ran every update as an animated batch: 600 ms of main thread
/// late in every second under a reader at the bottom, 325 ms under a reader far up in history
/// whose screen showed none of it, and the transcript 778 messages behind when the burst ended.
@Suite struct ConversationArrivalMotionTests {
    private let viewport: CGFloat = 650

    @Test func oneMessageSpringsInUnderAReaderAtTheBottom() {
        #expect(ConversationArrivalMotion.motion(followsBottom: true, arrivingHeight: 47, viewportHeight: viewport, firstChangedIndex: 120, lastVisibleIndex: 119) == .spring)
        // A typing indicator, a tapback, a status: nothing arrives, the spring still runs.
        #expect(ConversationArrivalMotion.motion(followsBottom: true, arrivingHeight: 0, viewportHeight: viewport, firstChangedIndex: 119, lastVisibleIndex: 119) == .spring)
        #expect(ConversationArrivalMotion.motion(followsBottom: true, arrivingHeight: 0, viewportHeight: viewport, firstChangedIndex: nil, lastVisibleIndex: nil) == .spring)
    }

    @Test func aScreenfulStillSprings() {
        #expect(ConversationArrivalMotion.motion(followsBottom: true, arrivingHeight: 650, viewportHeight: viewport, firstChangedIndex: 120, lastVisibleIndex: 119) == .spring)
    }

    @Test func aBurstTallerThanTheScreenLandsInPlace() {
        // Fifty messages: no row on screen before is on screen after, so there is nothing to
        // carry the eye, and the spring only showed the rows between flying past.
        #expect(ConversationArrivalMotion.motion(followsBottom: true, arrivingHeight: 650.5, viewportHeight: viewport, firstChangedIndex: 120, lastVisibleIndex: 119) == .none)
        #expect(ConversationArrivalMotion.motion(followsBottom: true, arrivingHeight: 9800, viewportHeight: viewport, firstChangedIndex: 120, lastVisibleIndex: 119) == .none)
        // A viewport not laid out yet has no room for a spring.
        #expect(ConversationArrivalMotion.motion(followsBottom: true, arrivingHeight: 47, viewportHeight: -20, firstChangedIndex: 0, lastVisibleIndex: nil) == .none)
    }

    /// One long reply is one row: it springs in as a short one does. Judged by height alone it
    /// landed with no motion, which a reply of Chief's longer than the screen showed every time.
    @Test func oneMessageTallerThanTheScreenStillSprings() {
        #expect(ConversationArrivalMotion.motion(followsBottom: true, arrivingHeight: 1900, arrivingMessages: 1, viewportHeight: viewport, firstChangedIndex: 120, lastVisibleIndex: 119) == .spring)
        // Two or more that tall together are a burst.
        #expect(ConversationArrivalMotion.motion(followsBottom: true, arrivingHeight: 1900, arrivingMessages: 2, viewportHeight: viewport, firstChangedIndex: 120, lastVisibleIndex: 119) == .none)
        // A viewport not laid out yet has no room for a spring.
        #expect(ConversationArrivalMotion.motion(followsBottom: true, arrivingHeight: 47, arrivingMessages: 1, viewportHeight: -20, firstChangedIndex: 0, lastVisibleIndex: nil) == .none)
    }

    @Test func aReaderInHistoryIsNotAnimatedForWhatTheyCannotSee() {
        // 1,400 rows below the last one on screen.
        #expect(ConversationArrivalMotion.motion(followsBottom: false, arrivingHeight: 0, viewportHeight: viewport, firstChangedIndex: 1500, lastVisibleIndex: 100) == .none)
        #expect(ConversationArrivalMotion.motion(followsBottom: false, arrivingHeight: 0, viewportHeight: viewport, firstChangedIndex: 102, lastVisibleIndex: 100) == .none)
        // A change that touches no row moves nothing.
        #expect(ConversationArrivalMotion.motion(followsBottom: false, arrivingHeight: 0, viewportHeight: viewport, firstChangedIndex: nil, lastVisibleIndex: 100) == .none)
    }

    @Test func aChangeOnScreenAnimatesInPlaceForAReaderInHistory() {
        // A tapback on a row they read, an edit above it, the row just below the screen.
        #expect(ConversationArrivalMotion.motion(followsBottom: false, arrivingHeight: 0, viewportHeight: viewport, firstChangedIndex: 96, lastVisibleIndex: 100) == .inPlace)
        #expect(ConversationArrivalMotion.motion(followsBottom: false, arrivingHeight: 0, viewportHeight: viewport, firstChangedIndex: 3, lastVisibleIndex: 100) == .inPlace)
        #expect(ConversationArrivalMotion.motion(followsBottom: false, arrivingHeight: 0, viewportHeight: viewport, firstChangedIndex: 101, lastVisibleIndex: 100) == .inPlace)
        // No row on screen to compare with (an empty transcript's first rows).
        #expect(ConversationArrivalMotion.motion(followsBottom: false, arrivingHeight: 0, viewportHeight: viewport, firstChangedIndex: 0, lastVisibleIndex: nil) == .inPlace)
    }
}
