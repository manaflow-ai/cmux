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
    /// pane keeps what it showed until then (``BrowserMovedPageWaiting``, the pane's paint hold). This test counts
    /// display refreshes, which are in its hands with Chromium's events; nothing here reads a clock. The stand-in
    /// shim and helpers are `CEFSparePageTests'` (`CEFSparePageFixture.swift`).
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
