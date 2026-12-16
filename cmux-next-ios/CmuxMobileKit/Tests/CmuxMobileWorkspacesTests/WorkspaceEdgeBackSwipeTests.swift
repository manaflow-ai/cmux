#if os(iOS)
import CmuxMobileDesign
import Testing
import UIKit
import WebKit
@testable import CmuxMobileWorkspaces

/// Aziz, 2026-12-04: "ensure that the native drag backward navigation from the left works, and
/// works gracefully, for all kinds of tabs that are opened in a workspace on iOS".
///
/// One owner per left-edge touch (`EdgeBackSwipe`, design/gesture-matrix.md "Left edge"): the
/// back swipe starts only in the leading strip, wins there over the page's drags, and a web page
/// with history walks its history instead. On the base the iOS 26 content pop started anywhere
/// (a TUI's or a code block's sideways drag left the workspace) and nothing ordered it against
/// the page's own pans at the edge. WorkspaceEdgeBackSwipeUITests drives it on every tab kind.
@MainActor
@Suite struct WorkspaceEdgeBackSwipeTests {
    private let width: CGFloat = 402

    @Test func theBackSwipeStartsOnlyInTheLeadingStrip() {
        #expect(EdgeBackSwipe.stripWidth == 20)
        for x: CGFloat in [0, 1, 10, 20] {
            #expect(EdgeBackSwipe.owner(touchDownX: x, width: width, canPop: true) == .back, "x \(x)")
        }
        // Mid-screen and just past the strip: the page's (a TUI's pan, a code block, a card).
        for x: CGFloat in [21, 31, 60, 201, 401] {
            #expect(EdgeBackSwipe.owner(touchDownX: x, width: width, canPop: true) == .page, "x \(x)")
        }
    }

    @Test func rightToLeftMirrorsTheStrip() {
        #expect(EdgeBackSwipe.owner(touchDownX: width - 1, width: width, rightToLeft: true, canPop: true) == .back)
        #expect(EdgeBackSwipe.owner(touchDownX: 1, width: width, rightToLeft: true, canPop: true) == .page)
    }

    @Test func nothingToPopOrAKeyBarKeepsTheTouchOnThePage() {
        #expect(EdgeBackSwipe.owner(touchDownX: 1, width: width, canPop: false) == .page)
        #expect(EdgeBackSwipe.owner(touchDownX: 1, width: width, canPop: true, excluded: true) == .page)
    }

    /// Safari's rule: a web page with history walks it from the edge; with none the swipe leaves.
    @Test func aWebPageWithHistoryWalksItsHistory() {
        #expect(EdgeBackSwipe.owner(touchDownX: 1, width: width, canPop: true, webPageHasHistory: { true }) == .pageHistory)
        #expect(EdgeBackSwipe.owner(touchDownX: 1, width: width, canPop: true, webPageHasHistory: { false }) == .back)
        // Asked only in the strip: the hit test never runs for a mid-screen touch.
        var asked = false
        _ = EdgeBackSwipe.owner(touchDownX: 200, width: width, canPop: true, webPageHasHistory: { asked = true; return true })
        #expect(!asked)
    }

    /// The content pop is asked once the finger has travelled (about 30 pt): judged from where it
    /// went down, and only a drag toward the trailing edge, so a vertical scroll from the edge
    /// still scrolls.
    @Test func theSwipeBeginsOnlyForARightwardDragFromTheStrip() {
        let down = CGPoint(x: 1, y: 400)
        #expect(EdgeBackSwipe.shouldBegin(touchDown: down, location: CGPoint(x: 31, y: 402), width: width))
        #expect(!EdgeBackSwipe.shouldBegin(touchDown: down, location: CGPoint(x: 8, y: 440), width: width))
        #expect(!EdgeBackSwipe.shouldBegin(touchDown: down, location: CGPoint(x: 0, y: 400), width: width))
        #expect(!EdgeBackSwipe.shouldBegin(touchDown: CGPoint(x: 120, y: 400), location: CGPoint(x: 150, y: 400), width: width))
        // Asked before any travel: the strip decides.
        #expect(EdgeBackSwipe.shouldBegin(touchDown: down, location: down, width: width))
        // No touch-down seen: its place less the slop.
        #expect(EdgeBackSwipe.shouldBegin(touchDown: nil, location: CGPoint(x: 50, y: 400), width: width))
        #expect(!EdgeBackSwipe.shouldBegin(touchDown: nil, location: CGPoint(x: 51, y: 400), width: width))
        // Right to left: toward the left edge.
        #expect(EdgeBackSwipe.shouldBegin(touchDown: CGPoint(x: width - 1, y: 400), location: CGPoint(x: width - 31, y: 400),
                                          width: width, rightToLeft: true))
    }

    /// In the strip the page's drags wait for the back swipe: pans (a TUI, the streamed page, a
    /// card), scroll views and swipes inside the page; never taps or long presses, never the
    /// swipe's own recognizers, never a view outside the page.
    @Test func thePagesDragsWaitForTheBackSwipe() {
        let page = UIView(frame: CGRect(x: 0, y: 0, width: width, height: 800))
        let content = UIView(frame: page.bounds)
        page.addSubview(content)
        let scroll = UIScrollView(frame: page.bounds)
        content.addSubview(scroll)
        let pan = UIPanGestureRecognizer()
        let swipe = UISwipeGestureRecognizer()
        let tap = UITapGestureRecognizer()
        let press = UILongPressGestureRecognizer()
        for recognizer in [pan, swipe, tap, press] { content.addGestureRecognizer(recognizer) }
        let pop = UIScreenEdgePanGestureRecognizer()
        let navigation = UIView()
        navigation.addSubview(page)
        navigation.addGestureRecognizer(pop)
        let outside = UIView()
        let outsidePan = UIPanGestureRecognizer()
        outside.addGestureRecognizer(outsidePan)

        #expect(EdgeBackSwipe.pageGestureWaits(pan, page: page, pops: [pop]))
        #expect(EdgeBackSwipe.pageGestureWaits(scroll.panGestureRecognizer, page: page, pops: [pop]))
        #expect(EdgeBackSwipe.pageGestureWaits(swipe, page: page, pops: [pop]))
        #expect(!EdgeBackSwipe.pageGestureWaits(tap, page: page, pops: [pop]))
        #expect(!EdgeBackSwipe.pageGestureWaits(press, page: page, pops: [pop]))
        #expect(!EdgeBackSwipe.pageGestureWaits(pop, page: page, pops: [pop]))
        #expect(!EdgeBackSwipe.pageGestureWaits(outsidePan, page: page, pops: [pop]))
        // Not the workspace's screen (a page pushed over it): nothing waits.
        #expect(!EdgeBackSwipe.pageGestureWaits(pan, page: nil, pops: [pop]))
    }

    /// The simulator streamed into a tab holds a finger while the back swipe decides, sends it
    /// once the swipe failed and drops it when the swipe took it.
    @Test func aRawTouchViewHoldsAFingerWhileTheSwipeDecides() {
        #expect(EdgeBackSwipe.phase([]) == .untracked)
        #expect(EdgeBackSwipe.phase([.failed]) == .untracked)
        #expect(EdgeBackSwipe.phase([.possible]) == .deciding)
        #expect(EdgeBackSwipe.phase([.failed, .possible]) == .deciding)
        #expect(EdgeBackSwipe.phase([.began]) == .took)
        #expect(EdgeBackSwipe.phase([.possible, .changed]) == .took)
    }

    /// The web page under the finger, found by hit test: only a web view that allows the swipe
    /// and can go back walks its history.
    @Test func theWebPageUnderTheFingerDecides() {
        let root = UIView(frame: CGRect(x: 0, y: 0, width: width, height: 800))
        let withHistory = HistoryWebView(frame: CGRect(x: 0, y: 0, width: width, height: 400), configuration: WKWebViewConfiguration())
        withHistory.allowsBackForwardNavigationGestures = true
        let noHistory = WKWebView(frame: CGRect(x: 0, y: 400, width: width, height: 400), configuration: WKWebViewConfiguration())
        noHistory.allowsBackForwardNavigationGestures = true
        root.addSubview(withHistory)
        root.addSubview(noHistory)
        #expect(WorkspaceBackSwipe.Controller.webPageWalksHistory(at: CGPoint(x: 1, y: 200), in: root))
        #expect(!WorkspaceBackSwipe.Controller.webPageWalksHistory(at: CGPoint(x: 1, y: 600), in: root))
        withHistory.allowsBackForwardNavigationGestures = false
        #expect(!WorkspaceBackSwipe.Controller.webPageWalksHistory(at: CGPoint(x: 1, y: 200), in: root))
        let plain = UIView(frame: CGRect(x: 0, y: 0, width: 20, height: 800))
        root.addSubview(plain)
        withHistory.allowsBackForwardNavigationGestures = true
        #expect(!WorkspaceBackSwipe.Controller.webPageWalksHistory(at: CGPoint(x: 1, y: 200), in: root))
    }
}

/// A web view with a page to go back to, without loading pages in a unit test.
private final class HistoryWebView: WKWebView {
    override var canGoBack: Bool { true }
}
#endif
