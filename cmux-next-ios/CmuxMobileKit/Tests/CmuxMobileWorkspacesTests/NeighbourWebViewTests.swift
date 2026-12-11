import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

#if os(iOS)
@testable import CmuxTabsKit
import SwiftUI
import UIKit
#endif

#if os(iOS)
/// A browser tab beside the active one is mounted as a live page (the tab strip's neighbours). Its
/// page built a `WKWebView` in its first body, on the main thread, in the first frame of every
/// workspace open next to a browser tab (2026-12-04 hang tour: 60 to 130 ms of a 0.8 s open). It now
/// waits, under its card, until the screen is still or a touch heads to it; the active tab's page
/// makes its web view at once, as before.
@MainActor @Suite struct NeighbourWebViewTests {
    /// ws-cmux lists t-claude (agent), t-zsh (terminal), t-docs (browser); no Mac is linked, so
    /// t-docs is this iPhone's own page.
    func source(active: String) -> WorkspaceTabsSource {
        let source = WorkspaceTabsSource(store: AppStore.mock(tabMemory: .inMemory([:])), workspaceID: "ws-cmux")
        source.opened()
        source.activate(active)
        return source
    }

    @Test func aBrowserNeighbourWaitsUnderItsCard() throws {
        let source = source(active: "t-zsh")
        let docs = try #require(source.workspaceTab("t-docs"))
        #expect(source.defersWebView(docs))
        #expect(source.existingBrowser("t-docs") == nil)
        #expect(!source.isContentReady("t-docs"))
    }

    @Test func aTouchHeadingToItBuildsItsWebView() throws {
        let source = source(active: "t-zsh")
        source.warmAhead("t-docs")
        let docs = try #require(source.workspaceTab("t-docs"))
        #expect(source.existingBrowser("t-docs") != nil)
        #expect(!source.defersWebView(docs))
        #expect(source.isContentReady("t-docs"))
        // Once: a second touch keeps the same page.
        let built = source.existingBrowser("t-docs")
        source.warmAhead("t-docs")
        #expect(source.existingBrowser("t-docs") === built)
    }

    @Test func theScreenGoingStillBuildsItsWebView() async throws {
        let source = source(active: "t-zsh")
        let start = ContinuousClock.now
        await source.buildNeighbourWebViewWhenIdle("t-docs")
        #expect(ContinuousClock.now - start >= WorkspaceTabsSource.neighbourWebViewDelay)
        #expect(source.existingBrowser("t-docs") != nil)
        #expect(source.isContentReady("t-docs"))
    }

    @Test func theActiveBrowserTabNeverWaits() throws {
        let source = source(active: "t-docs")
        let docs = try #require(source.workspaceTab("t-docs"))
        #expect(!source.defersWebView(docs))
        #expect(source.isContentReady("t-docs"))
    }

    /// With the horizontal tabs, each live page beside the active one has its own bottom row
    /// (TabsKit's `livePageTabs`). The browser row asked `browser(_:)` for its Keyboard toggle, which
    /// made the neighbour's web view from the row's body: the 2026-12-04 hang tour's 0.5 to 0.8 s
    /// first open of ws-cmux/t-zsh, beside t-docs, stacked under `WorkspaceTabAccessory`.
    @Test func aNeighboursBottomRowLeavesItsWebViewAlone() throws {
        let source = source(active: "t-zsh")
        var context = TabsKitContentContext(pageSize: CGSize(width: 402, height: 874), safeAreaInsets: EdgeInsets(),
                                            isInteractive: false, isZoomGestureActive: false,
                                            isToolbarCollapsed: false, onScroll: { _ in })
        context.showsTabStrip = true
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        defer { window.isHidden = true }
        let host = UIHostingController(rootView: WorkspaceTabAccessory(source: source, tabID: "t-docs", context: context))
        window.rootViewController = host
        window.isHidden = false
        for _ in 0..<3 {
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
        }
        #expect(host.view.intrinsicContentSize.height > 0 || host.sizeThatFits(in: window.bounds.size).height > 0,
                "the browser's bottom row never rendered")
        #expect(source.existingBrowser("t-docs") == nil, "the bottom row built its neighbour's web view")
        let docs = try #require(source.workspaceTab("t-docs"))
        #expect(source.defersWebView(docs))
        #expect(source.streamedPage(docs) == nil)
    }

    @Test func onlyBrowserTabsWait() throws {
        let source = source(active: "t-docs")
        for id in ["t-claude", "t-zsh"] {
            let tab = try #require(source.workspaceTab(id))
            #expect(!source.defersWebView(tab))
            #expect(source.isContentReady(id))
        }
    }
}
#endif
