import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import Testing

/// The Shift-hover link preview (CMUX-2260): hold Shift over a link and, after a short rest, a card
/// shows the link's address, then its page. Passing over links asks for nothing.
@MainActor @Suite(.serialized, .closesItsWindows) struct LinkPreviewTests {
    static let link = "https://example.com/docs/page"
    let start = ContinuousClock.now

    private func at(_ ms: Int) -> ContinuousClock.Instant { start.advanced(by: .milliseconds(ms)) }

    @Test func nothingShowsWithoutShiftOrBeforeTheRest() {
        var model = LinkPreviewModel()
        model.hover(Self.link, at: at(0))
        #expect(model.phase(at: at(1000)) == .none, "no Shift: never")
        #expect(model.nextChange(at: at(0)) == nil, "no wake is kept without Shift")
        model.shift(true, at: at(1000))
        #expect(model.phase(at: at(1100)) == .none, "rested 100 ms: not yet")
        #expect(model.nextChange(at: at(1100)) == at(1130))
    }

    @Test func theOutlineThenThePageShowAfterTheirDelays() throws {
        var model = LinkPreviewModel()
        model.shift(true, at: at(0))
        model.hover(Self.link, at: at(0))
        let url = try #require(URL(string: Self.link))
        #expect(model.phase(at: at(130)) == .outline(url))
        #expect(model.nextChange(at: at(130)) == at(430))
        #expect(model.phase(at: at(430)) == .read(url))
        #expect(model.nextChange(at: at(430)) == nil)
    }

    @Test func anotherLinkOrLettingShiftGoStartsOver() {
        var model = LinkPreviewModel()
        model.shift(true, at: at(0))
        model.hover(Self.link, at: at(0))
        model.hover("https://example.com/other", at: at(300))
        #expect(model.phase(at: at(400)) == .none, "the new link rested only 100 ms")
        model.hover("https://example.com/other", at: at(500)) // the same link again changes nothing
        #expect(model.phase(at: at(600)) != .none)
        model.shift(false, at: at(700))
        #expect(model.phase(at: at(2000)) == .none)
        model.hover(nil, at: at(2100))
        model.shift(true, at: at(2100))
        #expect(model.phase(at: at(3000)) == .none, "no link: nothing")
    }

    @Test(arguments: ["mailto:a@example.com", "javascript:alert(1)", "file:///etc/hosts", "not a url"])
    func onlyWebAddressesPreview(_ address: String) {
        var model = LinkPreviewModel()
        model.shift(true, at: at(0))
        model.hover(address, at: at(0))
        #expect(model.phase(at: at(1000)) == .none)
    }

    /// Near the page's bottom the card shows above the pointer; near its right edge it moves left; it never leaves the page.
    @Test func theCardStaysInsideThePage() {
        let page = CGSize(width: 1000, height: 700), card = LinkPreviewCardView.size
        #expect(LinkPreview.anchor(pointer: CGPoint(x: 100, y: 100), page: page) == CGPoint(x: 116, y: 116))
        let low = LinkPreview.anchor(pointer: CGPoint(x: 100, y: 600), page: page)
        #expect(low.y == 600 - 16 - card.height, "above the pointer")
        let right = LinkPreview.anchor(pointer: CGPoint(x: 950, y: 100), page: page)
        #expect(right.x == page.width - card.width)
        let small = LinkPreview.anchor(pointer: CGPoint(x: 10, y: 150), page: CGSize(width: 300, height: 200))
        #expect(small.x == 0 && small.y == 0, "a page smaller than the card: its top left")
    }

    @Test func thePreviewPageOpensNoWindowAndDownloadsNothing() {
        #expect(LinkPreviewPage.allows(targetsNewWindow: false, download: false))
        #expect(!LinkPreviewPage.allows(targetsNewWindow: true, download: false))
        #expect(!LinkPreviewPage.allows(targetsNewWindow: false, download: true))
        let page = LinkPreviewPage()
        #expect(!page.view.configuration.websiteDataStore.isPersistent, "a preview keeps nothing and sends none of the person's cookies")
        #expect(page.view.configuration.mediaTypesRequiringUserActionForPlayback == .all)
    }

    /// The card shows on the hovering chrome's page, over the page, and goes with the link.
    @Test func theCardShowsOnThePageAndGoesWithTheLink() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let page = MockBrowserEngine().makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://example.com/")))
        let chrome = BrowserChromeView(tab: page)
        chrome.frame = window.contentLayoutRect
        window.contentView = chrome
        window.orderFrontRegardless()
        chrome.layoutSubtreeIfNeeded()
        let preview = chrome.pageOverlays.linkPreview
        var clock = at(0)
        preview.now = { clock }
        preview.shiftHeld = { true }
        defer {
            preview.now = { .now }
            preview.shiftHeld = { NSEvent.modifierFlags.contains(.shift) }
            preview.hover(nil, in: chrome)
            window.orderOut(nil)
            window.close()
            page.close()
        }
        preview.hover(Self.link, in: chrome)
        #expect(preview.card == nil, "nothing before the rest")
        clock = at(200)
        preview.shiftChanged(true) // a later event (here: Shift again) renders at the new time
        let outline = try #require(preview.card)
        #expect(outline.text == "example.com/docs/page")
        #expect(!outline.showsPage, "the outline loads nothing")
        #expect(chrome.pageOverlays.views.contains { $0 === outline })
        clock = at(500)
        preview.shiftChanged(true)
        #expect(preview.card?.showsPage == true)
        #expect(preview.page?.shown?.absoluteString == Self.link)
        preview.shiftChanged(false)
        #expect(preview.card == nil, "letting Shift go takes the card away")
        #expect(preview.page == nil, "and lets its page go")
        #expect(!chrome.pageOverlays.views.contains { $0 is LinkPreviewCardView })
    }
}
