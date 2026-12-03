@testable import CmuxMobileFeed
import Testing

/// What an empty Feed draws under its chips (``FeedEmptyBody``): "Connecting to your Mac…"
/// before the Mac has answered, "All caught up" / "No events" once it has.
@Suite struct FeedEmptyBodyTests {
    @Test func anEmptyFeedBeforeTheMacAnswersSaysConnecting() {
        for filter in FeedFilter.allCases {
            #expect(FeedEmptyBody.resolve(isEmpty: true, sync: .connecting, filter: filter) == .connecting, "\(filter)")
        }
    }

    @Test func theEmptyStatesWaitForTheMacsAnswer() {
        #expect(FeedEmptyBody.resolve(isEmpty: true, sync: .live, filter: .needsYou) == .noEvents)
        #expect(FeedEmptyBody.resolve(isEmpty: true, sync: .live, filter: .all) == .noEvents)
        #expect(FeedEmptyBody.resolve(isEmpty: false, sync: .live, filter: .all) == nil, "rows on screen: no empty state")
        #expect(FeedEmptyBody.resolve(isEmpty: false, sync: .connecting, filter: .all) == nil, "rows on screen: no Connecting")
    }

    /// The account's cached snapshot already said what the Feed holds: a filter with no rows says
    /// so while the Mac reconnects, instead of "Connecting to your Mac…".
    @Test func aKnownFeedSaysEmptyWhileReconnecting() {
        #expect(FeedEmptyBody.resolve(isEmpty: true, sync: .connecting, filter: .needsYou, known: true) == .noEvents)
        #expect(FeedEmptyBody.resolve(isEmpty: true, sync: .connecting, filter: .all, known: true) == .noEvents)
        #expect(FeedEmptyBody.resolve(isEmpty: false, sync: .connecting, filter: .all, known: true) == nil)
    }
}
