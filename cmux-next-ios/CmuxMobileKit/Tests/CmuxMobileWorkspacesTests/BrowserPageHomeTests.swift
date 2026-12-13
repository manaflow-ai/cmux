import Foundation
import Testing
@testable import CmuxMobileWorkspaces

#if os(iOS)
import UIKit

/// A browser tab's web view is one view that every page of the tab shows. A page SwiftUI drops
/// after the page that replaced it (iPhone Duo's unfold swaps the Workspaces stack for a split
/// view) hands the web view back to the page that stays, instead of taking it away.
@MainActor
@Suite struct BrowserPageHomeTests {
    func page(_ model: BrowserTabModel) -> UIView {
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        model.pageHomes.claim(container)
        BrowserPage.move(model.webView, into: container)
        return container
    }

    func coordinator(_ model: BrowserTabModel) -> BrowserPage.Coordinator {
        let coordinator = BrowserPage.Coordinator()
        coordinator.model = model
        return coordinator
    }

    @Test func aPageDroppedAfterItsReplacementHandsTheWebViewBack() {
        let model = BrowserTabModel(url: nil)
        let kept = page(model)
        let extra = page(model)
        #expect(model.webView.superview === extra, "the newest page takes it")
        BrowserPage.dismantleUIView(extra, coordinator: coordinator(model))
        #expect(model.webView.superview === kept)
        #expect(model.webView.frame == kept.bounds)
    }

    @Test func aPageThatNoLongerHeldTheWebViewMovesNothing() {
        let model = BrowserTabModel(url: nil)
        let old = page(model)
        let new = page(model)
        BrowserPage.dismantleUIView(old, coordinator: coordinator(model))
        #expect(model.webView.superview === new)
    }

    @Test func theWebViewGoesUnderThePageOwnViews() {
        let model = BrowserTabModel(url: nil)
        let kept = page(model)
        let shelf = UIView()
        kept.addSubview(shelf)
        let extra = page(model)
        BrowserPage.dismantleUIView(extra, coordinator: coordinator(model))
        #expect(kept.subviews.first === model.webView, "the shelf stays on top")
        #expect(kept.subviews.last === shelf)
    }
}
#endif
