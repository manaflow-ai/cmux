import AppKit
@testable import CmuxNextPages
import CmuxNextTestSupport
import CmuxNextWakeupsTestSupport
import Foundation
import Testing

/// Aziz, 2026-12-07 (film): Cmd-, showed Settings with its detail column 584 pt too far right and cut off by the
/// pane's edge for 5 refreshes (83 ms), then at its place; on the reopen for 2 refreshes. "there must be no
/// incomprehensible state". The page had drawn at the content area's width and was shown in a pane 0.46 of the
/// window wide: WebKit shows the frame it has until the web process lays the document out again, and the pane's
/// guard asked only whether the page had ever painted. A page says which size the frame it holds was laid out
/// for (``PageDrawnSize``), so a host shows it when that is the size it has there.
@MainActor @Suite(.serialized, .closesItsWindows) struct PageDrawnSizeTests {
    private let root: URL
    private let descriptor = PageDescriptor(id: "test.drawn-size", resource: "drawn-size", namespaces: [])
    private let wide = CGSize(width: 1_600, height: 900)
    private let narrow = CGSize(width: 732, height: 900)

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("page-drawn-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("<!doctype html><title>Page</title>".utf8).write(to: root.appendingPathComponent("index.html"))
    }

    /// The page's frame waits, answered by the test: `swift test` windows get no compositor frames.
    private final class Frames {
        var asked: [(size: CGSize, done: @MainActor () -> Void)] = []
        var sizes: [CGSize] { asked.map(\.size) }

        @MainActor func answer() {
            let waiting = asked
            asked = []
            waiting.forEach { $0.done() }
        }
    }

    /// The page's words that its route is drawn, answered by the test.
    private final class Routes {
        var asked: [@MainActor () -> Void] = []
    }

    private struct Shown {
        let window: NSWindow
        let page: PageWebView
        let frames: Frames
        let clock: ManualClock

        @MainActor func close() {
            page.close()
            window.close()
        }
    }

    /// A loaded page `size` large in a window, not painted yet, its frame waits and settle clock in the test's hands.
    private func showPage(_ size: CGSize, tracked: Bool = true) async throws -> Shown {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -4_000, y: -4_000), size: wide),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        let page = try #require(PageWebView(descriptor: descriptor, root: root, testRoot: true, routes: [], route: "#/"))
        // The fixture document's commit forgets any paint: the test paints only once it loaded.
        _ = await page.waitUntilLoaded(within: .seconds(10))
        let frames = Frames()
        let clock = ManualClock()
        page.drawn.clock = clock
        page.drawn.frameWait = { size, done in frames.asked.append((size, done)) }
        page.frame = NSRect(origin: .zero, size: size)
        window.contentView?.addSubview(page)
        page.drawn.tracks = tracked
        return Shown(window: window, page: page, frames: frames, clock: clock)
    }

    private func resize(_ page: PageWebView, to size: CGSize) {
        page.setFrameSize(size)
        page.needsLayout = true
        page.layoutSubtreeIfNeeded()
    }

    /// Waits (wall clock, bounded) for work a timer started on the main actor.
    private func until(_ done: () -> Bool) async {
        let start = ContinuousClock.now
        while !done(), ContinuousClock.now - start < .seconds(5) {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    @Test func aPageKnowsItsSizeOnlyFromAFramePresentedAtIt() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let shown = try await showPage(wide)
        defer { shown.close() }
        #expect(!shown.page.drawn.has(wide), "a page that never painted passed as drawn")

        shown.page.notePainted()
        #expect(shown.frames.sizes == [wide], "the first paint did not ask for a frame at the size the page shows at")
        #expect(!shown.page.drawn.has(wide), "the size was known before a frame at it was presented")
        shown.frames.answer()
        #expect(shown.page.drawn.has(wide))
        #expect(!shown.page.drawn.has(narrow), "a page that drew 1600 wide passed as drawn for a 732-wide pane")
    }

    /// The kept Settings page: it drew at full width, its tab closed (it waits hidden) and it opens in a narrower
    /// pane. Hidden, WebKit draws nothing: sized to the pane there, it still holds the full-width frame.
    @Test func aPageResizedWhileHiddenStillHoldsItsOldFrame() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let shown = try await showPage(wide)
        defer { shown.close() }
        shown.page.notePainted()
        shown.frames.answer()

        shown.page.isHidden = true
        resize(shown.page, to: narrow)
        #expect(shown.frames.asked.isEmpty, "a hidden page was asked for a frame it cannot draw")
        #expect(shown.page.drawn.has(wide), "a hidden page forgot the frame it still holds")
        #expect(!shown.page.drawn.has(narrow), "a hidden page sized to its pane passed as drawn at the pane's size")

        // Shown again: whoever shows it hears once the frame at the size it has now is on screen.
        shown.page.isHidden = false
        var drew = false
        shown.page.drawn.when { drew = true }
        #expect(shown.frames.sizes == [narrow], "a host waiting to show the page did not get its frame asked at once")
        #expect(!drew, "the host was told before the frame at the pane's size")
        shown.frames.answer()
        #expect(drew)
        #expect(shown.page.drawn.has(narrow))
    }

    /// The pool's spare leaves the window when it is claimed and enters its pane at the pane's size.
    @Test func aPageOutOfItsWindowKeepsTheSizeItDrewAt() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let shown = try await showPage(wide)
        defer { shown.close() }
        shown.page.notePainted()
        shown.frames.answer()

        shown.page.removeFromSuperview()
        shown.page.setFrameSize(narrow)
        #expect(shown.page.drawn.has(wide))
        #expect(!shown.page.drawn.has(narrow))
        shown.window.contentView?.addSubview(shown.page)
        resize(shown.page, to: narrow)
        #expect(!shown.page.drawn.has(narrow), "back in a window at another size, the page passed as drawn before a frame")
        var drew = false
        shown.page.drawn.when { drew = true }
        shown.frames.answer()
        #expect(drew)
        #expect(shown.page.drawn.has(narrow))
    }

    @Test func aWaiterRunsAtOnceWhenTheFrameFits() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let shown = try await showPage(narrow)
        defer { shown.close() }
        shown.page.notePainted()
        shown.frames.answer()
        var drew = false
        shown.page.drawn.when { drew = true }
        #expect(drew, "a page that shows a frame at its size made its host wait")
        #expect(shown.frames.asked.isEmpty)
    }

    /// A window or divider drag lays the page out every refresh: nothing is asked of the page until the size stayed
    /// for ``PageDrawnSize/settle``, then one frame.
    @Test func aVisibleResizeAsksForOneFrameOnceTheSizeStayed() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let shown = try await showPage(wide)
        defer { shown.close() }
        shown.page.notePainted()
        shown.frames.answer()

        resize(shown.page, to: CGSize(width: 1_200, height: 900))
        #expect(!shown.page.drawn.has(wide), "the page is drawing at a new size: the frame on screen is not known")
        try await shown.clock.waitForSleeper()
        resize(shown.page, to: CGSize(width: 900, height: 900))
        resize(shown.page, to: narrow)
        #expect(shown.frames.asked.isEmpty, "a resize's layouts asked the page for frames")
        // The size changed inside the wait: one more round, still nothing asked.
        shown.clock.advance(by: PageDrawnSize.settle)
        try await shown.clock.waitForSleeper()
        #expect(shown.frames.asked.isEmpty, "a size that was still changing was asked for")
        shown.clock.advance(by: PageDrawnSize.settle)
        await until { !shown.frames.asked.isEmpty }
        #expect(shown.frames.sizes == [narrow])
        shown.frames.answer()
        #expect(shown.page.drawn.has(narrow))
    }

    @Test func anAnswerForASizeThePageLeftIsDropped() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let shown = try await showPage(wide)
        defer { shown.close() }
        shown.page.notePainted()
        resize(shown.page, to: narrow)
        shown.frames.answer() // the frame at the old size
        #expect(!shown.page.drawn.has(wide))
        #expect(!shown.page.drawn.has(narrow), "a frame at the old size passed as one at the new size")
    }

    /// A pool claim (and a new document) clears the page's paint: what it shows next is not what it drew.
    @Test func aClaimForgetsTheSize() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let shown = try await showPage(wide)
        defer { shown.close() }
        shown.page.notePainted()
        shown.frames.answer()
        #expect(shown.page.drawn.has(wide))

        shown.page.paintedUptime = nil
        #expect(!shown.page.drawn.has(wide), "a claimed page kept the size its parked document drew at")
        shown.page.notePainted()
        #expect(shown.frames.sizes == [wide])
        shown.frames.answer()
        #expect(shown.page.drawn.has(wide))
    }

    /// The paint probe waits for one animation frame, not for the viewport or for the window to present it: a claimed
    /// spare reported its paint while it could still show its parked size's layout. A tracked page is painted once
    /// a frame at the size it has is on screen.
    @Test func theProbesPaintCountsOnceAFrameAtThePagesSizeIsOnScreen() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let shown = try await showPage(narrow)
        defer { shown.close() }
        var painted = false
        shown.page.whenPainted { painted = true }

        shown.page.drawn.confirmPaint()
        #expect(!shown.page.hasPainted, "the probe's report alone made the page painted")
        #expect(shown.frames.sizes == [narrow])
        shown.frames.answer()
        #expect(shown.page.hasPainted)
        #expect(painted, "whoever waited for the paint was not told with the frame")
        #expect(shown.page.drawn.has(narrow))
        #expect(shown.page.drawn.lastArrival?.cause == .document)
        #expect(shown.page.drawn.lastArrival?.size == narrow)
    }

    /// A page that cannot draw where it is (hidden), or that nobody asks about, is painted by its probe as before.
    @Test func aPageThatCannotDrawIsPaintedByItsProbeAtOnce() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hidden = try await showPage(narrow)
        defer { hidden.close() }
        hidden.page.isHidden = true
        hidden.page.drawn.confirmPaint()
        #expect(hidden.page.hasPainted)
        #expect(hidden.frames.asked.isEmpty)

        let untracked = try await showPage(narrow, tracked: false)
        defer { untracked.close() }
        untracked.page.drawn.confirmPaint()
        #expect(untracked.page.hasPainted)
        #expect(untracked.frames.asked.isEmpty)
    }

    /// The kept Settings page comes on screen in a pane narrower than it drew at: it is unpainted again until it drew
    /// at the pane's size, so the pane's paint hold keeps the tab it showed.
    @Test func aPageShownHoldingAnotherSizesFrameIsUnpaintedUntilItDrewAtItsSize() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let shown = try await showPage(wide)
        defer { shown.close() }
        shown.page.notePainted()
        shown.frames.answer()
        shown.page.isHidden = true
        resize(shown.page, to: narrow)
        shown.page.isHidden = false

        shown.page.drawn.redrawIfStale()
        #expect(!shown.page.hasPainted, "a page holding a 1600-wide frame in a 732-wide place still counted as painted")
        #expect(shown.frames.sizes == [narrow])
        shown.frames.answer()
        #expect(shown.page.hasPainted)
        let arrival = try #require(shown.page.drawn.lastArrival)
        #expect(arrival.cause == .resized)
        #expect(arrival.held == wide)
        #expect(arrival.size == narrow)
    }

    @Test func aPageShownAtTheSizeItDrewAtKeepsItsPaint() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let shown = try await showPage(wide)
        defer { shown.close() }
        shown.page.notePainted()
        shown.frames.answer()
        shown.page.isHidden = true
        shown.page.isHidden = false

        shown.page.drawn.redrawIfStale()
        #expect(shown.page.hasPainted, "a page shown again at the size it drew at was made to wait")
        #expect(shown.frames.asked.isEmpty)
        #expect(shown.page.drawn.lastArrival == nil)
    }

    /// Settings reopened for the first time after a launch showed its pane EMPTY for 1 or 2 refreshes wherever no
    /// hold covered the kept page's return (10 of 10 launches of a Release build; none of the 9 later reopens): a
    /// page shown again at the size it drew at kept its paint, so its pane showed it at once, and WebKit showed
    /// nothing in that view until the web process drew again. The first return owes its frame; later ones do not.
    @Test func aKeptPagesFirstReturnOwesItsFrameAndALaterReturnKeepsItsPaint() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let shown = try await showPage(wide)
        defer { shown.close() }
        let page = shown.page
        let frames = shown.frames
        let host = try #require(shown.window.contentView)
        // Its first open: painted, and a frame at the size it has there presented.
        page.notePainted()
        frames.answer()
        try #require(page.hasPainted && page.drawn.has(wide), "the page holds no frame at the size it has in its window")

        // Its tab closed (the page is kept, out of any window) and its keeper shows it again in the same place.
        page.removeFromSuperview()
        page.drawn.returns(at: nil)
        host.addSubview(page)
        page.drawn.cameOnScreen(in: host)
        #expect(!page.hasPainted, "the kept page's first return counted as painted before it presented a frame there")
        #expect(frames.sizes == [wide])
        frames.answer()
        #expect(page.hasPainted)
        let arrival = try #require(page.drawn.lastArrival, "the first return's wait was not kept")
        #expect(arrival.cause.rawValue == "returned")
        #expect(arrival.held == wide)
        #expect(arrival.size == wide)

        page.removeFromSuperview()
        page.drawn.returns(at: nil)
        host.addSubview(page)
        page.drawn.cameOnScreen(in: host)
        #expect(page.hasPainted, "a later return at the size the page drew at was made to wait")
        #expect(frames.asked.isEmpty)
    }

    /// A page tab's view came on screen: its page is tracked from then on, also one that has not painted (a claimed
    /// spare, whose paint then waits for its frame), and a painted one holding another size's frame is unpainted again.
    @Test func aHostComingOnScreenTracksItsPageAndTakesBackAStaleFrame() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let shown = try await showPage(wide, tracked: false)
        defer { shown.close() }
        let host = try #require(shown.window.contentView)
        shown.page.drawn.cameOnScreen(in: host)
        #expect(shown.page.drawn.tracks, "an unpainted page was not tracked when its host came on screen")
        #expect(shown.frames.asked.isEmpty)
        shown.page.drawn.confirmPaint()
        #expect(!shown.page.hasPainted, "the probe's report alone made the page painted")
        shown.frames.answer()
        #expect(shown.page.drawn.has(wide))

        host.isHidden = true
        resize(shown.page, to: narrow)
        host.isHidden = false
        shown.page.drawn.cameOnScreen(in: host)
        #expect(!shown.page.hasPainted, "a page holding a 1600-wide frame in a 732-wide place still counted as painted")
        #expect(shown.frames.sizes == [narrow])
        shown.frames.answer()
        #expect(shown.page.hasPainted)
        #expect(shown.page.drawn.lastArrival?.cause == .resized)
        #expect(shown.page.drawn.lastArrival?.held == wide)
    }

    /// A frame that never answers (the web process gone in the wait) must not leave the page unpainted for good: every
    /// later show of it would then keep the tab before it to the hold's limit. After ``PageDrawnSize/giveUp`` it counts
    /// as painted, as it did before it was tracked, and its size stays unknown.
    /// Settings kept after its tab closed and opened again on another section by a link: the tab showed the old
    /// section's rows under the new selection for six refreshes (film 2026-12-08). A page asked for a route while
    /// nobody can see it holds the old route's frame: its paint waits for the page's word that the route is drawn,
    /// then for a frame, and its host keeps what it showed until then.
    @Test func aPageReroutedOutOfSightIsUnpaintedUntilItDrewTheRoute() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let shown = try await showPage(wide)
        defer { shown.close() }
        shown.page.notePainted()
        shown.frames.answer()
        let routes = Routes()
        shown.page.drawn.routeWait = { routes.asked.append($0) }
        shown.page.removeFromSuperview()

        shown.page.reopen(route: "#/other")
        #expect(!shown.page.hasPainted, "a page that holds another route's frame still counted as painted")
        #expect(routes.asked.isEmpty && shown.frames.asked.isEmpty, "a page nobody can see was asked for a frame")
        shown.window.contentView?.addSubview(shown.page)
        shown.page.drawn.reconcile()
        #expect(routes.asked.count == 1)
        #expect(shown.frames.asked.isEmpty, "a frame was asked for before the page said its route is drawn")
        routes.asked.removeFirst()()
        #expect(shown.frames.sizes == [wide])
        #expect(!shown.page.hasPainted)
        shown.frames.answer()
        #expect(shown.page.hasPainted)
        let arrival = try #require(shown.page.drawn.lastArrival)
        #expect(arrival.cause == .route)
        #expect(arrival.size == wide)
    }

    /// A page on screen changes route in sight: its host shows it, so nothing is held.
    @Test func aPageReroutedInSightKeepsItsPaint() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let shown = try await showPage(wide)
        defer { shown.close() }
        shown.page.notePainted()
        shown.frames.answer()
        let routes = Routes()
        shown.page.drawn.routeWait = { routes.asked.append($0) }

        shown.page.reopen(route: "#/other")
        #expect(shown.page.hasPainted, "a route change the reader watches took the page's paint back")
        #expect(routes.asked.isEmpty)
        #expect(shown.page.drawn.lastArrival == nil)
    }

    /// The Settings page made ahead of its first open (``KeptPage``), opened by a link to a section: it has not painted,
    /// so its first paint stays owed as it is, and the frame that paint waits for asks the route first. Its values
    /// were read for the section it was made on: a frame taken before the route drew would show that section.
    @Test func aPageNotPaintedYetAskedForARouteOutOfSightDrawsItBeforeItsFirstPaintCounts() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let shown = try await showPage(wide)
        defer { shown.close() }
        let routes = Routes()
        shown.page.drawn.routeWait = { routes.asked.append($0) }
        shown.page.removeFromSuperview()

        shown.page.reopen(route: "#/other")
        #expect(!shown.page.hasPainted)
        #expect(shown.page.drawn.framePrelude == PageDrawnSize.routeDrawnScript, "the page's first frame would not ask for the route")
        #expect(routes.asked.isEmpty && shown.frames.asked.isEmpty, "a page nobody can see was asked for a frame")
        shown.window.contentView?.addSubview(shown.page)
        shown.page.drawn.confirmPaint() // the document's paint probe, run once the page is where it shows
        #expect(routes.asked.count == 1)
        #expect(shown.frames.asked.isEmpty, "a frame was asked for before the page said its route is drawn")
        routes.asked.removeFirst()()
        #expect(shown.frames.sizes == [wide])
        #expect(!shown.page.hasPainted)
        shown.frames.answer()
        #expect(shown.page.hasPainted)
        #expect(shown.page.drawn.lastArrival?.cause == .document)
        #expect(shown.page.drawn.framePrelude.isEmpty, "a painted page still asks for a route before every frame")
    }

    /// A page that never says its route is drawn counts as painted at the bound; its late word asks for nothing.
    @Test func aRouteThatNeverAnswersCountsAfterTheBound() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let shown = try await showPage(wide)
        defer { shown.close() }
        shown.page.notePainted()
        shown.frames.answer()
        let routes = Routes()
        shown.page.drawn.routeWait = { routes.asked.append($0) }
        shown.page.isHidden = true
        shown.page.reopen(route: "#/other")
        shown.page.isHidden = false
        shown.page.drawn.reconcile()
        #expect(routes.asked.count == 1 && !shown.page.hasPainted)
        try await shown.clock.waitForSleeper()
        shown.clock.advance(by: PageDrawnSize.giveUp)
        await until { shown.page.hasPainted }
        #expect(shown.page.drawn.lastArrival?.gaveUp == true)
        #expect(shown.page.drawn.lastArrival?.cause == .route)
        let asked = shown.frames.asked.count
        routes.asked.removeFirst()()
        #expect(shown.frames.asked.count == asked, "a route's word after the bound asked for a frame of the old wait")
    }

    @Test func aPaintWhoseFrameNeverAnswersCountsAfterTheBound() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let shown = try await showPage(narrow)
        defer { shown.close() }
        shown.page.drawn.confirmPaint()
        #expect(!shown.page.hasPainted)
        try await shown.clock.waitForSleeper()
        shown.clock.advance(by: PageDrawnSize.giveUp)
        await until { shown.page.hasPainted }
        #expect(shown.page.hasPainted, "a page whose frame never answered stayed unpainted")
        #expect(shown.page.drawn.lastArrival?.gaveUp == true)
        #expect(!shown.page.drawn.has(narrow), "a frame that never answered counted as one at the page's size")
        // The answer that came too late is dropped; the frame asked for with the paint gives the size.
        shown.frames.answer()
        #expect(shown.page.drawn.has(narrow))
        #expect(shown.page.drawn.lastArrival?.gaveUp == true, "a frame after the paint was counted as the paint's")
    }

    /// An answered frame ends the bound: nothing counts the page painted a second time.
    @Test func anAnsweredPaintLeavesNoBoundBehind() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let shown = try await showPage(narrow)
        defer { shown.close() }
        shown.page.drawn.confirmPaint()
        try await shown.clock.waitForSleeper()
        shown.frames.answer()
        #expect(shown.page.hasPainted)
        let first = shown.page.drawn.lastArrival
        #expect(first?.gaveUp == false)
        shown.clock.advance(by: PageDrawnSize.giveUp)
        await Task.yield()
        #expect(shown.page.drawn.lastArrival == first)
        #expect(shown.frames.asked.isEmpty, "the bound asked the page again after its frame answered")
    }

    /// Only a page a host asks about pays for this.
    @Test func aPageNobodyAsksAboutIsAskedForNoFrame() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let shown = try await showPage(wide, tracked: false)
        defer { shown.close() }
        shown.page.notePainted()
        resize(shown.page, to: narrow)
        #expect(shown.frames.asked.isEmpty)
        #expect(shown.page.drawn.size == nil)
        #expect(!shown.page.drawn.tracks)
    }

    /// Waiting for released transcript rows uses MutationObserver and the transcript-restored event, never polling.
    @Test func rowsRestoredScriptIsEventDrivenWithoutPolling() {
        let script = PageDrawnSize.rowsRestoredScript
        #expect(script.contains("[data-rows-released]"))
        #expect(script.contains("MutationObserver"))
        #expect(script.contains("cmux-transcript-rows-restored"))
        #expect(!script.contains("setInterval"))
    }
}
