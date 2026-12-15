import Foundation
import Testing

#if os(iOS)
@testable import CmuxMobileModel
@testable import CmuxMobileWorkspaces
@testable import CmuxTabsKit
import UIKit

/// Aziz, 2026-12-14: the pinch that leaves a workspace tab took a web page's own pinch zoom.
/// Safari's rule: the pinch belongs to whoever owned it when it began. A page that can still zoom
/// out keeps the whole pinch; only a new pinch at its smallest zoom opens the tab grid.
@MainActor @Suite struct BrowserPinchZoomTests {
    /// Zoomed in when the pinch began: the page keeps it, even past its smallest zoom.
    @Test func aPinchThatBeganZoomedInStaysOnThePage() {
        for scale in [0.99, 0.96, 0.8, 0.4, 0.1] as [CGFloat] {
            #expect(PagePinch.decide(couldZoomOut: true, scale: scale) == .rejected, "scale \(scale)")
        }
    }

    /// At its smallest zoom when the pinch began: closing opens the grid, spreading zooms the page.
    @Test func aPinchThatBeganAtTheSmallestZoomOpensTheGrid() {
        #expect(PagePinch.decide(couldZoomOut: false, scale: 0.99) == .pending)
        #expect(PagePinch.decide(couldZoomOut: false, scale: 0.95) == .engaged)
        #expect(PagePinch.decide(couldZoomOut: false, scale: 1.02) == .rejected)
    }

    /// The workspace reads its own web page's zoom; a terminal never keeps the pinch.
    @Test func theWorkspaceReadsItsWebPagesZoom() throws {
        let source = WorkspaceTabsSource(store: AppStore.mock(tabMemory: .inMemory([:])), workspaceID: "ws-cmux")
        source.opened()
        source.activate("t-docs")
        // No Mac is linked: t-docs is this iPhone's own page, as its page view makes it.
        let docs = try #require(source.workspaceTab("t-docs"))
        let scroll = source.localBrowser(docs).webView.scrollView
        #expect(!source.contentCanZoomOut("t-docs"), "a page just loaded is at its smallest zoom")
        // A smallest zoom under the page's current one: the page can zoom out.
        scroll.minimumZoomScale = 0.5
        #expect(source.contentCanZoomOut("t-docs"))
        scroll.minimumZoomScale = scroll.zoomScale
        #expect(!source.contentCanZoomOut("t-docs"))
        #expect(!source.contentCanZoomOut("t-zsh"), "a terminal keeps opening the grid")
        #expect(!source.contentCanZoomOut("t-claude"))
    }

    @Test func aPageAHairAboveItsSmallestZoomIsAtIt() {
        #expect(TabsKitPageZoom.canZoomOut(zoomScale: 2.5, minimumZoomScale: 1))
        #expect(!TabsKitPageZoom.canZoomOut(zoomScale: 1.004, minimumZoomScale: 1))
    }
}
#endif
