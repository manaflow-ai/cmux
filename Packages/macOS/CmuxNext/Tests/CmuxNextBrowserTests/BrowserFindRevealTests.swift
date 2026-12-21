import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import Testing

/// Find in a Chromium page scrolls its active match into view (browser-find): the shim's FIND_RESULT
/// carries the final match rect, the find request answers with it, the reveal scrolls only when the
/// match is offscreen or under the find bar, and the "find" action's text seeds the bar and runs it.
@MainActor @Suite(.serialized, .closesItsWindows) struct BrowserFindRevealTests {
    // MARK: FIND_RESULT decoding

    @Test func findResultDecodesTheFinalMatchRect() {
        let event = CEFShimEvent(kind: 14, browser: 2, request: 5, a: 3, b: 2 | (1 << 32), s1: "{{10, 20}, {30, 40}}", s2: "")
        #expect(event == .findResult(browser: 2, count: 3, activeOrdinal: 2, isFinal: true,
                                     selection: CGRect(x: 10, y: 20, width: 30, height: 40)))
        #expect(event.browserID == 2)
    }

    @Test func findResultWithoutARectDecodesAZeroSelection() {
        let event = CEFShimEvent(kind: 14, browser: 2, request: 5, a: 0, b: 0, s1: "", s2: "")
        #expect(event == .findResult(browser: 2, count: 0, activeOrdinal: 0, isFinal: false, selection: .zero))
    }

    // MARK: The find request's answer

    @Test func theFinalResultAnswersWithItsSelection() async {
        var requests = CEFFindRequests()
        let rect = CGRect(x: 4, y: 900, width: 50, height: 18)
        let answer = await withCheckedContinuation { continuation in
            _ = requests.begin(continuation)
            requests.result(count: 7, active: 3, isFinal: false, selection: .zero) // an interim update answers nothing
            requests.result(count: 7, active: 3, isFinal: true, selection: rect)
        }
        #expect(answer.result == BrowserFindResult(matchFound: true, matchCount: 7, currentIndex: 3))
        #expect(answer.selection == rect)
    }

    @Test func cancelAnswersNoneAndNoRect() async {
        var requests = CEFFindRequests()
        let answer = await withCheckedContinuation { continuation in
            _ = requests.begin(continuation)
            requests.cancel()
        }
        #expect(answer.result == .none)
        #expect(answer.selection == .zero)
    }

    // MARK: The reveal decision

    private let viewport = CGRect(x: 0, y: 0, width: 800, height: 600)

    @Test func aVisibleMatchDoesNotScroll() {
        let match = CGRect(x: 100, y: 300, width: 40, height: 16)
        #expect(CEFFindRequests.revealScroll(for: match, viewport: viewport, occlusions: [], zoom: 1) == nil)
    }

    @Test func aMatchBelowTheViewportScrollsDownToCenterIt() {
        let match = CGRect(x: 100, y: 1500, width: 40, height: 20)
        let scroll = CEFFindRequests.revealScroll(for: match, viewport: viewport, occlusions: [], zoom: 1)
        #expect(scroll == CGVector(dx: 0, dy: 1510 - 300))
    }

    @Test func aMatchOffToTheRightScrollsOnlySideways() {
        let match = CGRect(x: 1200, y: 300, width: 40, height: 20)
        let scroll = CEFFindRequests.revealScroll(for: match, viewport: viewport, occlusions: [], zoom: 1)
        #expect(scroll == CGVector(dx: 1220 - 400, dy: 0))
    }

    @Test func theScrollIsInCSSPixelsAtTheTabsZoom() {
        let match = CGRect(x: 100, y: 1500, width: 40, height: 20)
        let scroll = CEFFindRequests.revealScroll(for: match, viewport: viewport, occlusions: [], zoom: 2)
        #expect(scroll == CGVector(dx: 0, dy: (1510 - 300) / 2))
    }

    @Test func aMatchUnderTheFindBarScrolls() {
        // The find bar along the top, in AppKit's bottom-left coordinates; the match near the page's top edge.
        let findBar = CGRect(x: 500, y: 540, width: 290, height: 50)
        let match = CGRect(x: 520, y: 20, width: 40, height: 16)
        #expect(CEFFindRequests.revealScroll(for: match, viewport: viewport, occlusions: [findBar], zoom: 1) != nil)
        // The same bar does not cover a match lower on the page.
        let clear = CGRect(x: 520, y: 200, width: 40, height: 16)
        #expect(CEFFindRequests.revealScroll(for: clear, viewport: viewport, occlusions: [findBar], zoom: 1) == nil)
    }

    @Test func noRectOrNoViewportDoesNotScroll() {
        #expect(CEFFindRequests.revealScroll(for: .zero, viewport: viewport, occlusions: [], zoom: 1) == nil)
        #expect(CEFFindRequests.revealScroll(for: CGRect(x: 0, y: 1500, width: 10, height: 10), viewport: .zero,
                                             occlusions: [], zoom: 1) == nil)
    }

    // MARK: Opening the find bar

    private func bar(pageText: String) -> (FindBarView, MockBrowserTab) {
        let tab = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: nil))
        tab.pageText = pageText
        let bar = FindBarView()
        bar.tab = tab
        return (bar, tab)
    }

    private func settle() async { for _ in 0..<8 { await Task.yield() } }

    @Test func openWithTextSeedsTheQueryAndFindsForward() async {
        let (bar, tab) = bar(pageText: "a needle and another needle")
        bar.open(text: "needle", takeFocus: false, reopening: false)
        await settle()
        #expect(bar.pill.query == "needle")
        #expect(tab.commands.contains(.find("needle", .forward)))
    }

    @Test func openWithTextReplacesTheLastQueryOnAnOpenBar() async {
        let (bar, tab) = bar(pageText: "old new")
        bar.pill.query = "old"
        bar.open(text: "new", takeFocus: false, reopening: false)
        await settle()
        #expect(bar.pill.query == "new")
        #expect(tab.commands.last == .find("new", .forward))
    }

    @Test func refocusingAnOpenBarWithoutTextDoesNotRestartFind() async {
        let (bar, tab) = bar(pageText: "needle")
        bar.pill.query = "needle"
        bar.open(text: nil, takeFocus: false, reopening: false)
        await settle()
        #expect(!tab.commands.contains { if case .find = $0 { true } else { false } })
    }

    @Test func reopeningWithTheLastQueryFindsItAgain() async {
        let (bar, tab) = bar(pageText: "needle")
        bar.pill.query = "needle"
        bar.open(text: nil, takeFocus: false, reopening: true)
        await settle()
        #expect(tab.commands.contains(.find("needle", .forward)))
    }
}
