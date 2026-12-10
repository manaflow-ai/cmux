import AppKit
@testable import CmuxNextApp
@testable import CmuxNextBrowser
@testable import CmuxNextDaemon
import Foundation
import Testing

/// A new WebKit tab's request reached the server at 121 ms where Chrome's did at 16 (tab-content bench, 30
/// workspaces, 2026-12-07): the stand-in's page was made only after the key's frame, and its first load waited for one
/// more commit. The page is made and its load starts in the turn the pane first asks for the tab; the pane still
/// gets nothing to show in the key's frame, and takes that same page, loading, once the frame is committed.
/// Orderings, not times.
@MainActor @Suite(.serialized) struct WebKitStandInLoadsInTurnTests {
    private func cache(afterFrame: @escaping (@escaping @MainActor () -> Void) -> Void) -> TabContentCache {
        TabContentCache(daemon: DaemonService(), cef: CEFEngine(layout: nil, stores: .inMemory(), signInCallbacks: CEFSignInCallbacks()),
                        fileInput: NoFileInput(), afterFrame: afterFrame)
    }

    private func standIn(_ url: String, engine: String = "webkit") -> TabModel {
        let provisional = ProvisionalTab()
        return TabModel(TabSnapshot(surface: provisional.surface, tabResourceID: ResourceID(rawValue: provisional.id), kind: .browser,
                                    url: url, browserRenderer: "frontend", browserEngine: engine))
    }

    @Test func theLoadStartsInTheTurnThePaneFirstAsksBeforeTheKeysFrame() throws {
        var afterFrame: [@MainActor () -> Void] = []
        let cache = cache { afterFrame.append($0) }
        let tab = standIn("about:blank#stand-in")
        defer { cache.release(tab.id); cache.webKit.spareTab.drop() }

        #expect(cache.browser(for: tab) == nil, "the pane shows the stand-in's toolbar row alone in the key's frame, as before")
        #expect(afterFrame.count == 1, "one ask after the frame, as before")
        // Still the key's turn: no frame was committed.
        let page = try #require(cache.webKit.tabAhead(BrowserTabID(rawValue: tab.id)), "no page was made in the key's turn")
        #expect(page.webView.isLoading || page.webView.url != nil, "the load did not start in the key's turn")
        #expect(cache.existingBrowser(tab.id) == nil, "the page is no content of the pane before the frame")

        var ready: [String] = []
        cache.onBrowserReady = { ready.append($0) }
        afterFrame.removeFirst()()
        #expect(ready == [tab.id])
        let entry = try #require(cache.browser(for: tab), "the pane gets the page once the frame is committed")
        #expect(entry.tab === page, "the pane took another page than the one that loads")
        #expect(cache.webKit.tabAhead(BrowserTabID(rawValue: tab.id)) == nil)
        #expect(afterFrame.isEmpty, "a load still waits for another commit")
    }

    /// A stand-in closed before its frame closes the page made for it.
    @Test func aStandInClosedBeforeTheFrameClosesItsPage() throws {
        var afterFrame: [@MainActor () -> Void] = []
        let cache = cache { afterFrame.append($0) }
        let tab = standIn("about:blank#closed")
        defer { cache.webKit.spareTab.drop() }
        #expect(cache.browser(for: tab) == nil)
        let page = try #require(cache.webKit.tabAhead(BrowserTabID(rawValue: tab.id)))
        cache.release(tab.id)
        #expect(page.isClosed, "the closed stand-in's page stayed open")
        #expect(cache.webKit.tabAhead(BrowserTabID(rawValue: tab.id)) == nil)
    }

    /// A Chromium stand-in whose engine still starts makes no WebKit page: its page is Chromium's, after the frame.
    @Test func aColdChromiumStandInMakesNoWebKitPage() throws {
        var afterFrame: [@MainActor () -> Void] = []
        let cache = cache { afterFrame.append($0) }
        cache.browserTabs.cefUnavailable = { nil }
        cache.chromiumNow.runs = { false }
        let tab = standIn("https://example.org/", engine: "cef")
        defer { cache.release(tab.id) }
        #expect(cache.browser(for: tab) == nil)
        #expect(afterFrame.count == 1)
        #expect(cache.webKit.tabAhead(BrowserTabID(rawValue: tab.id)) == nil)
    }
}
