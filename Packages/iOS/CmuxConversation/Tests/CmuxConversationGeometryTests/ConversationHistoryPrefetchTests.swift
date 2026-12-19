import CmuxConversationGeometry
#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Testing

/// Older history is read well before the reader reaches it: a page
/// comes over the network in about a second, and a fling outruns 1.5
/// screens of runway (iOS 26.5 simulator, ten hard flicks up on the
/// simulator's default latency: the transcript reached the top of what was
/// loaded 3 times and waited 0.9, 2.5 and 5.2 s there).
///
/// It lands near the top. Landed four screens ahead, the page made the content taller while
/// the reader was three quarters of the way up, and the scroll indicator jumped there (Aziz,
/// 2026-12-12).
@Suite struct ConversationHistoryPrefetchTests {
    @Test func readsThePageAheadFourScreensBeforeTheTop() {
        #expect(ConversationHistoryPrefetch.decision(distanceFromTop: 3599, viewport: 900) == .prefetch)
        #expect(ConversationHistoryPrefetch.decision(distanceFromTop: 800, viewport: 900) == .prefetch)
        #expect(ConversationHistoryPrefetch.decision(distanceFromTop: 3600, viewport: 900) == .none)
    }

    @Test func landsThePageEightHundredPointsFromTheTop() {
        #expect(ConversationHistoryPrefetch.decision(distanceFromTop: 799, viewport: 900) == .load)
        #expect(ConversationHistoryPrefetch.decision(distanceFromTop: 0, viewport: 900) == .load)
        // Past the top (a bounce, a fling's resting place above it).
        #expect(ConversationHistoryPrefetch.decision(distanceFromTop: -120, viewport: 900) == .load)
        // The same distance on a taller screen: points, not screens.
        #expect(ConversationHistoryPrefetch.decision(distanceFromTop: 799, viewport: 2000) == .load)
        #expect(ConversationHistoryPrefetch.decision(distanceFromTop: 800, viewport: 2000) == .prefetch)
    }

    /// A viewport shorter than a fifth of that distance (a split view, a keyboard and a tall
    /// composer): the page never lands farther than it is read ahead.
    @Test func aShortViewportLandsWithinItsFourScreens() {
        #expect(ConversationHistoryPrefetch.decision(distanceFromTop: 399, viewport: 100) == .load)
        #expect(ConversationHistoryPrefetch.decision(distanceFromTop: 400, viewport: 100) == .none)
    }

    /// A reader who went back down more than six screens no longer wants it
    /// (a failed request stops retrying); in between nothing changes.
    @Test func stopsWantingItSixScreensDown() {
        #expect(ConversationHistoryPrefetch.decision(distanceFromTop: 5400, viewport: 900) == .none)
        #expect(ConversationHistoryPrefetch.decision(distanceFromTop: 5401, viewport: 900) == .stop)
    }

    /// The page below a window that is away from the newest messages is read from the device
    /// and lands at once, four screens ahead as before.
    @Test func thePageBelowIsWantedFourScreensAhead() {
        #expect(ConversationHistoryPrefetch.wantsPage(distance: 3599, viewport: 900))
        #expect(ConversationHistoryPrefetch.wantsPage(distance: 0, viewport: 900))
        #expect(!ConversationHistoryPrefetch.wantsPage(distance: 3600, viewport: 900))
    }
}
