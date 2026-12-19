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

    /// Safari's still tab frame (2026-12-14): the page holds the picture it showed from its
    /// first shrinking frame and through the grid, and is live again when let go. Before, a web
    /// page opened on the iPhone was the one page that stayed live as its card.
    @Test func aHeldPageShowsTheFrameItHadUntilItIsLetGo() async throws {
        let model = BrowserTabModel(url: nil)
        let window = UIWindow(frame: model.webView.frame)
        window.addSubview(model.webView)
        window.isHidden = false
        defer { window.isHidden = true }
        #expect(model.heldFrame == nil)
        model.holdFrame(true)
        for _ in 0..<2000 where model.heldFrame == nil { try await Task.sleep(for: .milliseconds(5)) }
        let held = try #require(model.heldFrame, "the page holds the picture taken at the hold")
        #expect(model.snapshot === held, "the grid card shows the same picture")
        model.holdFrame(false)
        #expect(model.heldFrame == nil, "let go, the page is live at once")
        #expect(model.snapshot === held, "the card keeps the picture")
    }

    /// A picture that comes after the page was let go (a zoom turned back at once) is the card's
    /// only: it never covers the live page.
    @Test func aPictureThatComesAfterTheReleaseIsNotHeld() async throws {
        let model = BrowserTabModel(url: nil)
        let window = UIWindow(frame: model.webView.frame)
        window.addSubview(model.webView)
        window.isHidden = false
        defer { window.isHidden = true }
        model.holdFrame(true)
        model.holdFrame(false)
        for _ in 0..<2000 where model.snapshot == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(model.snapshot != nil)
        #expect(model.heldFrame == nil)
    }

    /// A page with no window (its card was opened; the page is built at the landing) holds nothing.
    @Test func aPageThatIsNotOnScreenHoldsNothing() {
        let model = BrowserTabModel(url: nil)
        model.holdFrame(true)
        #expect(model.heldFrame == nil)
        model.holdFrame(false)
        #expect(model.heldFrame == nil)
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
