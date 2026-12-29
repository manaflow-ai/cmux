import AppKit
@testable import CmuxNextFeedClient
import Testing

@Suite("FeedNeedsYouSection cache")
@MainActor
struct FeedNeedsYouSectionCacheTests {
    @Test func skipsResizeWhenCappedHeightIsUnchanged() {
        let section = FeedNeedsYouSection(page: NSView())
        var resizes = 0
        section.onResize = { resizes += 1 }

        section.waiting = 1
        #expect(resizes == 1)
        #expect(section.intrinsicContentSize.height == FeedNeedsYouSection.height(waiting: 1))

        section.waiting = 1
        #expect(resizes == 1)

        section.waiting = 3
        #expect(resizes == 2)
        #expect(section.intrinsicContentSize.height == FeedNeedsYouSection.height(waiting: 3))

        section.waiting = 4
        #expect(resizes == 2)
        #expect(section.intrinsicContentSize.height == FeedNeedsYouSection.height(waiting: 4))

        section.hubCards = 2
        #expect(resizes == 3)

        section.hubCards = 3
        #expect(resizes == 3)

        section.zoom = 1.25
        #expect(resizes == 4)
        #expect(section.fittingSize.height == FeedNeedsYouSection.height(waiting: 4, hubCards: 3, zoom: 1.25))
    }
}
