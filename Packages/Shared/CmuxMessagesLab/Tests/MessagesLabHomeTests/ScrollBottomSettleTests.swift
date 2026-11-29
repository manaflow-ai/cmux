import Testing
@testable import MessagesLabHome

/// Leo (ask-f2414f5c8e): "when i scroll to bottom ... it jolts me up a bit to make sure i am within some pixel
/// amount from the bottom". The rubber band past the bottom pinned the transcript, and the next change while the
/// Chief worked put the clip back on the bottom at once. The model's push now waits for AppKit's own settle.
struct ScrollBottomSettleTests {
    @Test func holdsWhileLiveScrollIsPastTheBottom() {
        #expect(TranscriptScrollView.holdsBottomSettle(clipY: 1012, target: 1000, bottomY: 1000, live: true, wheelAge: nil))
    }

    @Test func holdsDuringTheSettleAfterTheLift() {
        #expect(TranscriptScrollView.holdsBottomSettle(clipY: 1006, target: 1000, bottomY: 1000, live: false, wheelAge: 0.3))
        // The model's pin can sit past AppKit's last origin (HomeKeyTranscriptSyncTests): still the bottom.
        #expect(TranscriptScrollView.holdsBottomSettle(clipY: 1006, target: 1004, bottomY: 1000, live: false, wheelAge: 0.3))
    }

    @Test func pushesWhenNoScrollOfThePersonRuns() {
        #expect(!TranscriptScrollView.holdsBottomSettle(clipY: 1006, target: 1000, bottomY: 1000, live: false, wheelAge: nil))
        #expect(!TranscriptScrollView.holdsBottomSettle(clipY: 1006, target: 1000, bottomY: 1000, live: false, wheelAge: 5))
    }

    @Test func pushesInsideTheRangeOrToAPlaceAboveTheBottom() {
        // At or above the bottom: no overshoot, the push goes through (sends, jumps, prepends).
        #expect(!TranscriptScrollView.holdsBottomSettle(clipY: 1000, target: 1000, bottomY: 1000, live: true, wheelAge: 0))
        #expect(!TranscriptScrollView.holdsBottomSettle(clipY: 900, target: 1000, bottomY: 1000, live: true, wheelAge: 0))
        // Past the bottom but the model wants a row above it (a jump): the push goes through.
        #expect(!TranscriptScrollView.holdsBottomSettle(clipY: 1010, target: 400, bottomY: 1000, live: true, wheelAge: 0))
    }
}
