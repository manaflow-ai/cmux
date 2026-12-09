import CmuxNextDesign
import Testing
import WebKit

/// New WebKit pages fill the live web content process groups (``WebProcessFill``). The groups used to
/// remember only their first page, weakly, and count every page ever made: once that page went or the
/// count reached 8, the next page started a new process while the old one kept its other pages.
@MainActor
struct WebProcessFillTests {
    /// 8 pages, the first and three more released, 4 opened: they join the 4 left (one process), where
    /// the first-page grouping started a second process (2 for 8 pages).
    @Test func aReleasedFirstPageHandsItsGroupToTheLivePages() throws {
        let fill = WebProcessFill(pagesPerProcess: 8)
        let (pool, store) = (WKProcessPool(), WKWebsiteDataStore.nonPersistent())
        var views = (0..<8).map { _ in Self.make(fill, pool, store) }
        #expect(fill.livePagesPerGroup == [8])
        for view in views.prefix(4) { WebViewRetirement.closePage(view) }
        views.removeFirst(4)
        #expect(fill.livePagesPerGroup == [4])
        for _ in 0..<4 {
            let view = Self.make(fill, pool, store)
            let related = try #require(Self.related(view))
            #expect(views.contains { $0 === related })
            views.append(view)
        }
        #expect(fill.livePagesPerGroup == [8])
    }

    /// 40 pages, then 30 times one released (spread over the groups) and one opened: still 5 groups of
    /// 8. The first-page grouping ended at 10 processes for the same 40 pages.
    @Test func releasesAndOpensKeepTheGroupsFull() {
        let fill = WebProcessFill(pagesPerProcess: 8)
        let (pool, store) = (WKProcessPool(), WKWebsiteDataStore.nonPersistent())
        var views = (0..<40).map { _ in Self.make(fill, pool, store) }
        #expect(fill.livePagesPerGroup == [8, 8, 8, 8, 8])
        for round in 0..<30 {
            let gone = views.remove(at: (round * 7) % views.count)
            WebViewRetirement.closePage(gone)
            views.append(Self.make(fill, pool, store))
        }
        #expect(fill.livePagesPerGroup.count == 5)
        #expect(fill.livePagesPerGroup.allSatisfy { $0 == 8 })
    }

    /// A new page goes to the fullest group with room, and no group ever passes the cap.
    @Test func theFullestGroupWithRoomFillsFirstAndNoneExceedsTheCap() {
        let fill = WebProcessFill(pagesPerProcess: 8)
        let (pool, store) = (WKProcessPool(), WKWebsiteDataStore.nonPersistent())
        var views = (0..<20).map { _ in Self.make(fill, pool, store) }
        #expect(fill.livePagesPerGroup == [8, 8, 4])
        for view in [views[0], views[1]] { WebViewRetirement.closePage(view) }
        views.removeFirst(2)
        #expect(fill.livePagesPerGroup == [6, 8, 4])
        // Two fill the first group (6 is fuller than 4), three the last.
        for _ in 0..<5 { views.append(Self.make(fill, pool, store)) }
        #expect(fill.livePagesPerGroup == [8, 8, 7])
        for _ in 0..<5 { views.append(Self.make(fill, pool, store)) }
        #expect(fill.livePagesPerGroup == [8, 8, 8, 4])
        #expect(fill.livePagesPerGroup.allSatisfy { $0 <= 8 })
    }

    /// A page of another data store or pool never joins a group (WebKit shares no process then).
    @Test func aPageOfAnotherStoreOrPoolStartsItsOwnGroup() {
        let fill = WebProcessFill(pagesPerProcess: 8)
        let pool = WKProcessPool()
        let first = Self.make(fill, pool, .nonPersistent())
        let otherStore = Self.make(fill, pool, .nonPersistent())
        let otherPool = Self.make(fill, WKProcessPool(), first.configuration.websiteDataStore)
        #expect(Self.related(otherStore) == nil)
        #expect(Self.related(otherPool) == nil)
        #expect(fill.livePagesPerGroup == [1, 1, 1])
    }

    private static func make(_ fill: WebProcessFill, _ pool: WKProcessPool, _ store: WKWebsiteDataStore) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.processPool = pool
        configuration.websiteDataStore = store
        let placement = fill.prepare(configuration)
        let view = WKWebView(frame: .zero, configuration: configuration)
        fill.joined(view, placement)
        return view
    }

    private static func related(_ view: WKWebView) -> WKWebView? {
        view.configuration.value(forKey: "_relatedWebView") as? WKWebView
    }
}
