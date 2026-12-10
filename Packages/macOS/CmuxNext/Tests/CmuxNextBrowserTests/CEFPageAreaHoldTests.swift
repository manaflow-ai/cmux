import AppKit
@testable import CmuxNextBrowser
import Foundation
import Testing

extension CEFSparePageSuites {
    /// Return on a New Tab page made a web tab for the typed address and its pane showed that tab in the key's turn:
    /// the pane's page area was its bare ground until the site's first frame (User: "old content stays until the new
    /// one can be drawn; never an empty pane").
    ///
    /// A web tab made for an address has no page until a pane shows it. Chromium makes its browser after that frame,
    /// the address loads, and the tab's page area is see-through over the pane's ground until the committed document
    /// owns it: it painted content, or its load ended, and its background was read (`CEFTab.documentDidSettle`). The
    /// pane keeps what it showed until then (``BrowserMovedPageWaiting``, the pane's paint hold, and
    /// ``CEFPageAreaFrames``, the wait). These tests count display refreshes, which are in their hands with
    /// Chromium's events; nothing here reads a clock. The stand-in shim and helpers are `CEFSparePageTests'`
    /// (`CEFSparePageFixture.swift`).
    @MainActor @Suite struct CEFPageAreaHoldTests {
        typealias Rig = CEFSparePageTests

        /// A view of `tab` as the pane's paint hold asks it (the browser's view in the App).
        final class Shown: BrowserMovedPageWaiting {
            let tab: any BrowserTab
            init(_ tab: any BrowserTab) { self.tab = tab }
        }

        /// A pane's show of a web tab's view over what it showed, as `PaneContentView.show` and `PanePaintHold` do
        /// it: the view is asked before it goes into the pane and once more when it is in, and the pane keeps what it
        /// showed while either said yes, until the view tells it.
        @MainActor final class Pane {
            /// The pane still shows what it showed before the web tab.
            private(set) var keeps = false
            /// How often the view told the pane to show it.
            private(set) var told = 0

            func show(_ view: Shown, _ install: () -> Void) {
                let before = view.awaitsFirstPaint
                install()
                guard before || view.awaitsFirstPaint else { return }
                keeps = true
                view.whenFirstPainted { [self] in
                    keeps = false
                    told += 1
                }
            }
        }

        /// The display's refreshes. One is bare when the pane keeps nothing and the tab's document does not own its
        /// page area: the pane's ground is all there is to see.
        @MainActor final class Glass {
            let frames = ManualFrames()
            private(set) var refreshes = 0
            private(set) var bare = 0

            func refresh(_ pane: Pane, _ tab: CEFTab) {
                frames.tick()
                refreshes += 1
                if !pane.keeps, !(tab.pastFirstRealPage && tab.documentSettled) { bare += 1 }
            }
        }

        /// From the key to the page: no refresh between what the pane showed and the page's own area is bare.
        @Test func aPaneShowsNoBareGroundBetweenWhatItShowedAndANewWebTabsPage() throws {
            let (runtime, root) = try Rig.runtime()
            defer { Rig.tearDown(runtime, root) }
            let (host, tab, glass) = newTab(runtime)
            let pane = Pane()

            pane.show(Shown(tab)) { show(tab, inPane: host.key.pane) }
            glass.refresh(pane, tab) // Chromium has not made the page's browser yet
            try create(tab, in: host, runtime)
            glass.refresh(pane, tab)
            runtime.handle(.loadingState(browser: 10, loading: true, canGoBack: false, canGoForward: false))
            glass.refresh(pane, tab)
            runtime.handle(.loadStart(browser: 10, url: Rig.address.absoluteString, fromPost: false))
            #expect(tab.pastFirstRealPage && !tab.documentSettled, "the document did not commit, or settled before it painted")
            glass.refresh(pane, tab)
            glass.refresh(pane, tab)
            tab.documentDidSettle() // it painted content and its background was read
            for _ in 0..<CEFMovedPageFrames.refreshBound { glass.refresh(pane, tab) }

            #expect(glass.bare == 0, "refreshes of bare ground between what the pane showed and the page's own area, of \(glass.refreshes)")
            #expect(!pane.keeps, "the pane still keeps what it showed after the page's document owns its area")
        }

        /// The counts of one wait. A pane asks before the tab's view is in it. Once its host shows the tab the view
        /// says no again, and it never says its page was moved: a workspace's first frame asks the views on screen,
        /// and waits for no page's load. The wait reads one refresh at a time, ends at the last of the refreshes in
        /// a row that read the document as the owner, and reads nothing after.
        @Test func aWaitEndsAtTheLastOfTheRefreshesThatReadTheDocumentAsTheOwner() throws {
            let (runtime, root) = try Rig.runtime()
            defer { Rig.tearDown(runtime, root) }
            let (host, tab, glass) = newTab(runtime)
            let shown = Shown(tab), pane = Pane()
            let areas = host.commitLayoutWait.pageAreas

            #expect(shown.awaitsFirstPaint, "a tab no pane shows, whose document is on its way, is not waited for")
            #expect(!shown.awaitsMovedPage, "a tab that never changed window says its page was moved")
            pane.show(shown) { show(tab, inPane: host.key.pane) }
            #expect(!shown.awaitsFirstPaint && !shown.awaitsMovedPage, "a tab its host shows says it waits: a workspace's first frame would wait for its load")
            let wait = try #require(areas.pending(for: tab), "the pane's hold started no wait")
            try commit(tab, in: host, runtime, glass, pane)
            #expect(pane.keeps && wait.refreshesRead == 3, "refreshes read until the document committed")

            tab.documentDidSettle() // it painted content and its background was read
            for _ in 1..<CEFPageAreaFrames.ownedRefreshes { glass.refresh(pane, tab) }
            #expect(pane.keeps && !wait.isDone, "the wait ended before the page's pixels could reach the glass")
            glass.refresh(pane, tab)
            #expect(!pane.keeps && pane.told == 1 && wait.isDone, "the wait did not end at the last refresh of the document as the owner")
            #expect(wait.refreshesRead == 3 + CEFPageAreaFrames.ownedRefreshes, "refreshes read until the wait ended")
            glass.refresh(pane, tab)
            #expect(wait.refreshesRead == 3 + CEFPageAreaFrames.ownedRefreshes && pane.told == 1, "a refresh was read after the wait ended")
            #expect(areas.pending(for: tab) == nil && glass.bare == 0, "a wait is left, or a refresh was bare")
        }

        /// A document that never owns its page area is waited for no longer than the bound, counted in refreshes.
        @Test func aDocumentThatNeverPaintsIsWaitedForNoLongerThanTheBound() throws {
            let (runtime, root) = try Rig.runtime()
            defer { Rig.tearDown(runtime, root) }
            let (host, tab, glass) = newTab(runtime)
            let pane = Pane()

            pane.show(Shown(tab)) { show(tab, inPane: host.key.pane) }
            let wait = try #require(host.commitLayoutWait.pageAreas.pending(for: tab))
            try commit(tab, in: host, runtime, glass, pane)
            for _ in 3..<(CEFPageAreaFrames.refreshBound - 1) { glass.refresh(pane, tab) }
            #expect(pane.keeps && !wait.isDone, "the wait ended before its bound")
            glass.refresh(pane, tab)
            #expect(!pane.keeps && pane.told == 1, "the wait outlived its bound")
            #expect(wait.refreshesRead == CEFPageAreaFrames.refreshBound, "refreshes read")
        }

        /// A load that fails, or that ends with no document (a download), ends the wait at the next refresh: nothing
        /// is coming to wait for.
        @Test(arguments: [true, false]) func aLoadThatFailsOrEndsWithNoDocumentEndsTheWait(fails: Bool) throws {
            let (runtime, root) = try Rig.runtime()
            defer { Rig.tearDown(runtime, root) }
            let (host, tab, glass) = newTab(runtime)
            let pane = Pane()

            pane.show(Shown(tab)) { show(tab, inPane: host.key.pane) }
            let wait = try #require(host.commitLayoutWait.pageAreas.pending(for: tab))
            try create(tab, in: host, runtime)
            glass.refresh(pane, tab)
            runtime.handle(.loadingState(browser: 10, loading: true, canGoBack: false, canGoForward: false))
            glass.refresh(pane, tab)
            if fails {
                runtime.handle(.loadError(browser: 10, code: -105, text: "net::ERR_NAME_NOT_RESOLVED", url: Rig.address.absoluteString, chromiumInterstitial: false))
            } else {
                runtime.handle(.loadingState(browser: 10, loading: false, canGoBack: false, canGoForward: false))
            }
            #expect(pane.keeps && !tab.state.isLoading, "the load did not end")
            glass.refresh(pane, tab)
            #expect(!pane.keeps && pane.told == 1 && wait.refreshesRead == 3, "the wait went on with no document coming")
        }

        /// A document whose load ends before any paint report settles through its background read
        /// (`CEFTab.documentDidPaint`): the wait goes on through that read, though the tab loads no more.
        @Test func aLoadThatEndsBeforeAnyPaintReportIsWaitedForThroughItsBackgroundRead() throws {
            let (runtime, root) = try Rig.runtime()
            defer { Rig.tearDown(runtime, root) }
            let (host, tab, glass) = newTab(runtime)
            let pane = Pane()

            pane.show(Shown(tab)) { show(tab, inPane: host.key.pane) }
            try commit(tab, in: host, runtime, glass, pane)
            runtime.handle(.loadEnd(browser: 10, httpStatus: 200))
            #expect(!tab.state.isLoading && !tab.documentSettled && tab.pageBackdropReading == tab.pageBackdropDocument, "the load's end did not start the document's background read")
            glass.refresh(pane, tab)
            #expect(pane.keeps, "the wait ended at the load's end, before the document owned its page area")
            tab.documentDidSettle() // the read answered
            for _ in 0..<CEFPageAreaFrames.ownedRefreshes { glass.refresh(pane, tab) }
            #expect(!pane.keeps && pane.told == 1 && glass.bare == 0, "the pane did not swap once the document owned its page area")
        }

        /// No wait where a pane's show has the page to show, or none is coming: a tab with no address, and a tab
        /// whose document owns its page area, which is every tab that drew (a switch back to it). Its next document
        /// is waited for again, from its commit, while no pane shows the tab.
        @Test func aTabWithItsPageOrWithNoneComingIsShownAtOnce() throws {
            let (runtime, root) = try Rig.runtime()
            defer { Rig.tearDown(runtime, root) }
            let (blankHost, blank, _) = newTab(runtime, address: nil)
            let blankPane = Pane()
            blankPane.show(Shown(blank)) { show(blank, inPane: blankHost.key.pane) }
            #expect(!blankPane.keeps && blankPane.told == 0, "a tab with no address was waited for")
            #expect(blankHost.commitLayoutWait.pageAreas.pending(for: blank) == nil)

            let (host, tab, glass) = newTab(runtime)
            let shown = Shown(tab), first = Pane()
            first.show(shown) { show(tab, inPane: host.key.pane) }
            try commit(tab, in: host, runtime, glass, first)
            tab.documentDidSettle()
            for _ in 0..<CEFPageAreaFrames.ownedRefreshes { glass.refresh(first, tab) }
            #expect(!first.keeps && first.told == 1)
            runtime.handle(.loadingState(browser: 10, loading: false, canGoBack: false, canGoForward: false)) // its load ends

            tab.contentDidDisappear() // its pane shows another tab
            #expect(host.visibleTab == nil && !shown.awaitsFirstPaint, "a tab that drew is waited for at a switch back to it")
            let back = Pane()
            back.show(shown) { show(tab, inPane: host.key.pane) }
            #expect(!back.keeps && back.told == 0 && host.commitLayoutWait.pageAreas.pending(for: tab) == nil, "a switch back to a tab that drew kept the pane's other tab")

            tab.contentDidDisappear()
            runtime.handle(.loadingState(browser: 10, loading: true, canGoBack: false, canGoForward: false))
            #expect(!shown.awaitsFirstPaint, "a tab that loads its next document, with the one it drew still in its page area, is waited for")
            runtime.handle(.loadStart(browser: 10, url: "https://example.org/", fromPost: false))
            #expect(shown.awaitsFirstPaint && !shown.awaitsMovedPage, "a hidden tab whose new document has not painted is not waited for")
        }

        /// A pane with no Chromium window yet and a web tab made for `address` (Return on a New Tab page), which no
        /// pane shows. The pane's refreshes are the test's.
        private func newTab(_ runtime: CEFRuntime, address: URL? = Rig.address) -> (CEFPaneHost, CEFTab, Glass) {
            let host = runtime.host(for: CEFPaneKey(pane: BrowserPaneID(rawValue: UUID().uuidString), profile: .default))
            host.endOfTurn = { $0() }
            let glass = Glass()
            host.commitLayoutWait = CEFCommitLayoutWait(frames: glass.frames.frames)
            let tab = CEFTab(id: .random(), profile: .default, host: host, runtime: runtime)
            tab.container.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
            host.add(tab)
            if let address { tab.load(address) }
            return (host, tab, glass)
        }

        /// Chromium makes the shown tab's browser, starts its load and commits its document, with a refresh after
        /// each: 3 refreshes.
        private func commit(_ tab: CEFTab, in host: CEFPaneHost, _ runtime: CEFRuntime, _ glass: Glass, _ pane: Pane) throws {
            try create(tab, in: host, runtime)
            glass.refresh(pane, tab)
            runtime.handle(.loadingState(browser: 10, loading: true, canGoBack: false, canGoForward: false))
            glass.refresh(pane, tab)
            runtime.handle(.loadStart(browser: 10, url: Rig.address.absoluteString, fromPost: false))
            glass.refresh(pane, tab)
        }

        /// Chromium makes the browser of the tab `host` shows (browser 10 in window 1), after the frame that showed
        /// the tab (`CEFPaneHost.createAfterCommit`).
        private func create(_ tab: CEFTab, in host: CEFPaneHost, _ runtime: CEFRuntime) throws {
            host.createDeferred()
            SpareSpy.windows[10] = 1
            runtime.handle(.afterCreated(browser: 10, request: try #require(runtime.pendingWindows.first { $0.value === host }?.key), window: 1))
            #expect(tab.browserID == 10 && host.visibleTab === tab)
        }

        /// The App shows `tab` in its pane `pane`: it names the pane, then the tab's view appears in that pane's
        /// page area (`CEFTabContentView.viewDidMoveToWindow`).
        private func show(_ tab: CEFTab, inPane pane: BrowserPaneID) {
            tab.willShow(inPane: pane)
            tab.contentDidAppear(in: tab.container)
        }
    }
}
