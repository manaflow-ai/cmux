import AppKit
import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextDesign
@testable import CmuxNextPages
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Testing

/// Aziz, 2026-12-07 (film): Cmd-, showed Settings with its detail column 584 pt too far right and cut off by the
/// pane's edge for 5 refreshes, then at its place ("there must be no incomprehensible state"). Two things showed a
/// frame laid out for another width. A page from the spare pool had painted at its parking's size, and the pane's
/// guard (`awaitsFirstPaint`) asked nothing else: a page tab's page counts as painted only with a frame laid out for
/// the size it has in its tab (``PageDrawnSize/cameOnScreen(in:)``), so the pane's paint hold covers it. And the page
/// carried its parking's autoresizing mask: its tab's view, made empty, got the pane's frame before it was in a
/// window, AppKit grew the page by that frame, and the page laid out for twice the pane's width before its own.
@MainActor @Suite(.serialized, .closesItsWindows) struct PageTabAwaitsItsPaneSizeTests {
    /// The page's frame waits, answered by the test: `swift test` windows get no compositor frames.
    private final class Frames {
        var asked: [(size: CGSize, done: @MainActor () -> Void)] = []

        @MainActor func answer() {
            let waiting = asked
            asked = []
            waiting.forEach { $0.done() }
        }
    }

    /// A claimed page arrives unpainted (the pool's spare, parked at the window's size): its paint probe reports after
    /// one animation frame, whatever size that frame was laid out for. In its tab the page counts as painted only
    /// once it presented a frame at the size it has there, so the pane keeps what it showed until then.
    @Test(.timeLimit(.minutes(1))) func anUnpaintedPageInItsTabIsPaintedOnlyWithAFrameAtItsSize() throws {
        let pane = CGSize(width: 732, height: 900)
        let page = try #require(PageWebView(descriptor: .files, routes: []))
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -4_000, y: -4_000), size: pane), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        defer { page.close(); window.close() }
        let frames = Frames()
        page.drawn.frameWait = { size, done in frames.asked.append((size, done)) }

        let view = InternalPageView(key: "settings", page: .settings, content: page)
        view.frame = NSRect(origin: .zero, size: pane)
        window.contentView?.addSubview(view)
        view.layoutSubtreeIfNeeded()
        #expect(page.drawn.tracks, "a page tab's page was not tracked once its tab came on screen")

        page.drawn.confirmPaint() // its paint probe reports
        #expect(!page.hasPainted, "the probe's report alone made the page painted")
        #expect(frames.asked.last?.size == pane, "the page was not asked for a frame at the size it has in its tab")
        frames.answer()
        #expect(page.hasPainted)
        #expect(page.drawn.lastArrival?.cause == .document)
        #expect(page.drawn.lastArrival?.size == pane)
    }

    /// His film: the kept Settings page, drawn 1600 wide, opens as a tab in a pane 732 wide. The pane keeps the tab
    /// it showed until the page drew at the pane's size, and only then shows Settings.
    @Test(.timeLimit(.minutes(1))) func aPaneKeepsItsTabUntilTheArrivingPageDrewAtThePanesSize() throws {
        let wide = CGSize(width: 1_600, height: 900)
        let page = try #require(PageWebView(descriptor: .files, routes: []))
        let first = NSWindow(contentRect: NSRect(origin: NSPoint(x: -4_000, y: -4_000), size: wide), styleMask: [.borderless],
                             backing: .buffered, defer: false)
        let window = NSWindow(contentRect: NSRect(x: -4_000, y: -2_000, width: 732, height: 900), styleMask: [.titled],
                              backing: .buffered, defer: false)
        first.isReleasedWhenClosed = false
        window.isReleasedWhenClosed = false
        for made in [first, window] { made.orderFrontRegardless() }
        defer { page.close(); first.close(); window.close() }
        let frames = Frames()
        page.drawn.frameWait = { size, done in frames.asked.append((size, done)) }

        // Shown full width once: painted, and a frame at that width presented.
        let before = InternalPageView(key: "settings-1", page: .settings, content: page)
        before.frame = NSRect(origin: .zero, size: wide)
        first.contentView?.addSubview(before)
        before.layoutSubtreeIfNeeded()
        page.notePainted()
        frames.answer()
        before.removeFromSuperviewDetachingSubviews() // its tab closed; the page is kept

        let reveal = LaunchReveal()
        reveal.markAllReady()
        let pane = PaneContentView(stripModel: TabStripModel(tabs: [TabItem(id: TabID("other"), title: "Other"),
                                                                     TabItem(id: TabID("settings"), title: "Settings")]), reveal: reveal)
        pane.frame = window.contentLayoutRect
        window.contentView = pane
        pane.layoutSubtreeIfNeeded()
        let other = InternalPageView(key: "other", page: .settings, content: NSView())
        pane.show(other)
        pane.layoutSubtreeIfNeeded()

        let view = InternalPageView(key: "settings-2", page: .settings, content: page)
        pane.show(view)
        pane.layoutSubtreeIfNeeded()
        #expect(!page.hasPainted, "a page holding a 1600-wide frame counted as painted in a 732-wide pane")
        #expect(pane.paintHold.kept === other, "the pane showed the arriving page before it drew at the pane's size")
        #expect(view.alphaValue == 0)
        #expect(!other.isHidden)
        #expect(frames.asked.last?.size == view.bounds.size, "the page was not asked for a frame at the pane's size")

        frames.answer()
        #expect(page.hasPainted)
        #expect(pane.paintHold.kept == nil, "the pane kept the old tab after the page drew at its size")
        #expect(view.alphaValue == 1)
        #expect(page.drawn.lastArrival?.cause == .resized)
        #expect(page.drawn.lastArrival?.held == wide)
    }

    /// The frame he saw on a reopen, where the page kept the pane's size all along: the page carries the mask the spare
    /// pool's parking gave it (`PageHostPool.park`), and the pane gives the tab's view its frame before it adds it
    /// (`PaneContentView.install`). The page keeps the size it has until the tab's layout places it: a kept page gets
    /// no other size at all, so its web content is never asked to lay out for one.
    @Test(arguments: [CGSize(width: 437, height: 682), CGSize(width: 1_100, height: 720)])
    func aPageKeepsItsSizeWhenItsTabsViewGetsThePanesFrame(_ had: CGSize) {
        let pane = NSRect(x: 0, y: 0, width: 437, height: 682)
        let page = NSView(frame: NSRect(origin: .zero, size: had))
        page.autoresizingMask = [.width, .height]
        let view = InternalPageView(key: "kept", page: .settings, content: page)
        view.frame = pane
        #expect(page.frame.size == had, "the page was resized before its tab's layout: its web content lays out for that size first")
        view.layoutSubtreeIfNeeded()
        #expect(page.frame == pane)
    }

    /// A native page (the docked Home) has no web page: its tab comes on screen as before.
    @Test func aNativePageTabHoldsNothing() {
        let window = NSWindow(contentRect: NSRect(x: -4_000, y: -4_000, width: 732, height: 900), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = InternalPageView(key: "native", page: .settings, content: NSView())
        view.frame = NSRect(x: 0, y: 0, width: 732, height: 900)
        window.contentView?.addSubview(view)
        #expect(view.shownGeneration == 1)
        #expect(!view.awaitsFirstPaint)
    }
}
