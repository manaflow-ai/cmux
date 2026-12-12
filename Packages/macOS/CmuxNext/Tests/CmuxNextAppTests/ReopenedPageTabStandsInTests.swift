import AppKit
import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextDesign
@testable import CmuxNextPages
import CmuxNextPagesTestSupport
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Foundation
import Testing

/// User 2026-12-08 (Reopen Closed Tab on a Markdown file tab beside a web tab): from the frame the strip drew the
/// reopened tab selected, the pane still showed the web tab's address row and page for 6 to 9 refreshes, then an
/// empty page; the tab read its file name 3 refreshes before its title (three takes, films of a bench build). His
/// rule: a stale address row is inaccurate state, and a tab shows its content at once, never an empty pane.
///
/// A file page tab that comes back is shown in the key's turn on a page made anew. Its view stands in for that page
/// (`PageUnseenPlacement.standIn`): it shows at once, with its own bar, over the picture of the page kept as the tab
/// closed (`ClosedPagePictures`) or over the pane's ground, and the pane takes no paint hold for it, so the tab
/// before it is not kept. The file's title is kept from the close until the file is read again
/// (`PageTabDocumentTitles`).
///
/// Runs a real pane in a window, with the Chromium page's test double. Not asked here: what a frame shows (the film
/// asks that), and the reopen's own path through the daemon (`ClosedPageTabLooksTests` asks the store's half).
@MainActor @Suite(.serialized, .closesItsWindows) struct ReopenedPageTabStandsInTests {
    private final class Rig {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled],
                              backing: .buffered, defer: false)
        let pane = PaneContentView(stripModel: TabStripModel(tabs: [TabItem(id: TabID("a"), title: "A"), TabItem(id: TabID("b"), title: "B")]),
                                   reveal: LaunchReveal(deadline: .zero))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("page-tab-stands-in-\(UUID().uuidString)", isDirectory: true)
        /// The tab the pane shows before the page tab (the web tab of the report).
        let before = NSView()
        private var pages: [PageWebView] = []

        init() throws {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try Data("<!doctype html><title>Page</title>".utf8).write(to: root.appendingPathComponent("index.html"))
            window.isReleasedWhenClosed = false
            pane.barOrder = .aboveToolbar
            pane.frame = window.contentLayoutRect
            window.contentView = pane
            window.orderFrontRegardless()
            show(before)
        }

        func show(_ view: NSView) {
            pane.show(view)
            pane.layoutSubtreeIfNeeded()
        }

        /// A Markdown page tab on a page made anew that shows in Chromium and has not painted, under a bar of its own.
        func pageTab(_ key: String) async throws -> (view: InternalPageView, page: PageWebView, bar: NSView) {
            let descriptor = PageDescriptor(id: "test.page-tab-stands-in", resource: "page-tab-stands-in", namespaces: [])
            let page = try #require(PageWebView(descriptor: descriptor, root: root, routes: [], route: "#/", chromium: FakeChromiumHosting()))
            pages.append(page)
            await page.chromiumStart?.value
            try #require(page.showsChromium && !page.hasPainted, "setup: the page does not show in Chromium, or painted already")
            let bar = NSView()
            bar.translatesAutoresizingMaskIntoConstraints = false
            bar.heightAnchor.constraint(equalToConstant: 30).isActive = true
            return (InternalPageView(key: key, page: .markdown, content: page, topBar: bar), page, bar)
        }

        /// The tab views the pane draws now.
        var shown: [NSView] {
            pane.contentHost.subviews.filter { !$0.isHidden && $0.alphaValue > 0 }
        }

        func tearDown() {
            for page in pages { page.close() }
            window.orderOut(nil)
            window.close()
            try? FileManager.default.removeItem(at: root)
        }
    }

    @MainActor private final class Count {
        var asked = 0, letGo = 0
    }

    private static func picture() -> NSImage {
        NSImage(size: NSSize(width: 400, height: 300), flipped: false) { rect in
            NSColor.gray.setFill()
            rect.fill()
            return true
        }
    }

    /// The reopened tab, three times with a kept picture and three times with none: the test counts the shows in which
    /// the pane kept the tab before it (a paint hold), and those in which anything but the tab's own view is drawn.
    /// Before, every one of them: the tab's view was clear under the hold until its page's first frame.
    @Test(.timeLimit(.minutes(1))) func aTabThatComesBackShowsItsOwnViewAtOnceAndTheTabBeforeItIsNotKept() async throws {
        let rig = try Rig()
        defer { rig.tearDown() }
        var held = 0, othersDrawn = 0, pagesInSight = 0, takes = 0
        for kept in [Self.picture(), nil, Self.picture(), nil, Self.picture(), nil] {
            rig.show(rig.before)
            let (view, page, bar) = try await rig.pageTab("tab-\(takes)")
            takes += 1
            view.pagePlacement.standIn(over: kept, top: PageWebView.chromiumFrameBand)
            try #require(view.pagePlacement.standsIn, "setup: the view does not stand in for its page")
            #expect(!view.awaitsFirstPaint, "a view that stands in for its page asks its pane to wait for the page's first frame")

            rig.show(view)

            if rig.pane.paintHold.kept != nil { held += 1 }
            if rig.shown.map(ObjectIdentifier.init) != [ObjectIdentifier(view)] || view.alphaValue != 1 { othersDrawn += 1 }
            if !view.pagePlacement.isUnseen || !page.liesOutsideWindowContent { pagesInSight += 1 }
            #expect(bar.window === rig.window && !bar.isHiddenOrHasHiddenAncestor, "the tab's own bar is not on screen")
            #expect((view.pagePlacement.picture != nil) == (kept != nil))
            #expect(view.pagePlacement.picture.map { $0.superview === view } ?? true, "the kept picture is not in the tab's own view")

            page.notePainted()
            rig.pane.layoutSubtreeIfNeeded()

            #expect(!view.pagePlacement.standsIn, "the page painted and its view still stands in for it")
            #expect(!view.pagePlacement.isUnseen && page.frame.minX == 0, "the painted page is not back in place")
            #expect(view.pagePlacement.picture == nil, "the placement still holds the picture of a page that painted")
            #expect(!view.awaitsFirstPaint)
        }
        #expect(held == 0, "\(held) of \(takes) shows of a tab that came back kept the tab before it")
        #expect(othersDrawn == 0, "\(othersDrawn) of \(takes) shows of a tab that came back drew something else than its own view")
        #expect(pagesInSight == 0, "\(pagesInSight) of \(takes) pages that had not painted lay in sight under their view")
    }

    /// The control: the same tab with no stand-in is held back, and the tab before it stays (what the report showed).
    @Test(.timeLimit(.minutes(1))) func aPageTabThatDoesNotStandInStillWaitsForItsFirstFrame() async throws {
        let rig = try Rig()
        defer { rig.tearDown() }
        let (view, page, _) = try await rig.pageTab("tab-plain")
        #expect(view.awaitsFirstPaint)
        rig.show(view)
        #expect(rig.pane.paintHold.kept === rig.before, "a page tab that has not painted and does not stand in is shown at once")
        page.notePainted()
        #expect(rig.pane.paintHold.kept == nil)
        // A page that painted has nothing to stand in for.
        view.pagePlacement.standIn(over: Self.picture())
        #expect(!view.pagePlacement.standsIn && view.pagePlacement.picture == nil)
    }

    /// The picture of a closing tab: taken of a view that draws, then the view is let go; the newest two are kept and
    /// each is given once. A view that does not draw (not in a window) is let go in the same turn, with no picture.
    @Test(.timeLimit(.minutes(1))) func aClosingTabsPageIsPicturedOnceAndTheNewestTwoAreKept() async throws {
        let rig = try Rig()
        defer { rig.tearDown() }
        let (view, page, _) = try await rig.pageTab("tab-closing")
        rig.show(view)
        page.notePainted()
        try #require(view.keepsDrawnNow && view.window != nil, "setup: the view does not draw")
        let pictures = ClosedPagePictures(), count = Count()
        pictures.snapshotOverride = { _ in
            count.asked += 1
            return Self.picture()
        }

        for tab in ["tab_1", "tab_2", "tab_3"] { pictures.keep(view, of: tab) { count.letGo += 1 } }
        #expect(count.letGo == 0, "the view was let go before its picture was in")
        for _ in 0..<500 where count.letGo < 3 { await Task.yield() }

        #expect(count.asked == 3 && count.letGo == 3, "asked \(count.asked) pictures, let \(count.letGo) views go: want 3 and 3")
        #expect(pictures.tabs == ["tab_2", "tab_3"], "kept \(pictures.tabs): want the newest \(ClosedPagePictures.limit)")
        let given = [pictures.take("tab_3"), pictures.take("tab_3"), pictures.take("tab_1")].compactMap { $0 }
        #expect(given.count == 1, "\(given.count) pictures given for a tab asked twice and a tab past the limit: want 1")
        #expect(given.first?.top == PageWebView.chromiumFrameBand, "a Chromium page's picture starts under its frame band")
        #expect(pictures.tabs == ["tab_2"])

        let (unshown, _, _) = try await rig.pageTab("tab-unshown")
        pictures.keep(unshown, of: "tab_4") { count.letGo += 1 }
        pictures.keep(nil, of: "tab_5") { count.letGo += 1 }
        #expect(count.letGo == 5 && count.asked == 3, "a view that does not draw was not let go at once, or was pictured")
        #expect(pictures.tabs == ["tab_2"])
    }

    /// A file's title from its last tab's close until the file is read again: the tab that comes back is named for it
    /// at once (0 reads of the file name), and a title read since counts.
    @Test func aFilesTitleIsKeptFromItsLastTabsCloseForTheTabThatComesBack() {
        let titles = PageTabDocumentTitles()
        let folder = "/page-tab-titles-\(UUID().uuidString)", path = folder + "/plan.md"
        titles.read("# The plan\n\nSteps.\n", of: path)
        #expect(titles.name(of: path, heading: true) == "The plan", "setup: the file's title is not read from its text")

        titles.forget(path)

        #expect(titles.name(of: path, heading: true) == "The plan", "the tab that came back is named \(titles.name(of: path, heading: true))")
        #expect(titles.name(of: folder + "/other.md", heading: true) != "The plan", "another file is named for it")
        #expect(titles.name(of: path, heading: false) != "The plan", "a tab that is not named for its title is")
        // The file read again (a page loaded it): that title counts, and is the one kept at the next close.
        titles.read("# Another plan\n", of: path)
        #expect(titles.name(of: path, heading: true) == "Another plan")
        titles.forget(path)
        #expect(titles.name(of: path, heading: true) == "Another plan")

        // Bounded: the newest `closedLimit` files.
        let others = (0...PageTabDocumentTitles.closedLimit).map { folder + "/note-\($0).md" }
        for other in others {
            titles.read("# Kept\n", of: other)
            titles.forget(other)
        }
        let named = others.filter { titles.name(of: $0, heading: true) == "Kept" }.count
        #expect(named == PageTabDocumentTitles.closedLimit, "\(named) closed files keep their title: want \(PageTabDocumentTitles.closedLimit)")
    }
}
