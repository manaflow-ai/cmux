import AppKit
import CmuxNextAgentPane
@testable import CmuxNextApp
@testable import CmuxNextBrowser
import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Testing

/// cx-pd83 (nxdog89-v1): the browser import card ("Import bookmarks, history and passwords from
/// Google Chrome") stayed at the bottom of the pane after Cmd-T showed a New Tab page in it. The
/// card floats on the window's overlay host, not in the browser's views, so it must leave the
/// screen with its tab and come back when the tab shows again. Runs a real pane and a real WebKit
/// browser tab in a window, as the app shows them.
@MainActor @Suite(.serialized, .closesItsWindows) struct BrowserImportCardTabSwitchTests {
    /// A tab that draws nothing until it paints, as the New Tab page (an agent page) does.
    final class UnpaintedPage: NSView, PaneFirstPaintGated {
        private var painted = false
        private var waiting: [() -> Void] = []
        var awaitsFirstPaint: Bool { !painted }
        func whenFirstPainted(_ body: @escaping () -> Void) {
            if painted { body() } else { waiting.append(body) }
        }

        func paint() {
            painted = true
            let callbacks = waiting
            waiting = []
            callbacks.forEach { $0() }
        }
    }

    struct Pane {
        let window: NSWindow
        let pane: PaneContentView
        let chrome: BrowserChromeView
        let page: WebKitTab

        init() {
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled],
                              backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            pane = PaneContentView(stripModel: TabStripModel(tabs: [TabItem(id: TabID("browser"), title: "Example")]),
                                   reveal: LaunchReveal(deadline: .zero))
            // The tab bar above the toolbar (the default): no header band, so a switch to a page
            // that has not painted holds the browser on screen (`PaneContentView.show`).
            pane.barOrder = .aboveToolbar
            pane.browserPageStays = { _ in true } // its controller's answer while the tab's page is still on screen (its hide is owed)
            pane.frame = window.contentLayoutRect
            window.contentView = pane
            window.orderFrontRegardless()
            page = WebKitEngine(fileInput: NoFileInput(), stores: .inMemory()).makeWebKitTab()
            chrome = BrowserChromeView(tab: page)
            pane.show(chrome)
            pane.layoutSubtreeIfNeeded()
        }

        /// The card the browser offers now, as the import offer service shows it.
        func offer() -> NSView? {
            let offer = BrowserCookieImportOffer(icons: [], title: "Import bookmarks, history and passwords from Google Chrome",
                                                 importTitle: "Import…", notNowTitle: "Not Now")
            chrome.showCookieImportOffer(offer) { _ in }
            pane.layoutSubtreeIfNeeded()
            return chrome.currentCookieImportCard
        }

        /// Whether `card` is on screen: presented on this window's overlay host, and not hidden there
        /// in place while its tab is off screen.
        func shows(_ card: NSView?) -> Bool {
            guard let card else { return false }
            return card.window?.parent === window && !card.isHiddenOrHasHiddenAncestor
        }

        /// What the card's page and the card look like now (a diagnostic for a red run).
        func why(_ card: NSView?) -> String {
            let page = chrome.contentContainer
            let shown = PageFloatingOverlays.shownArea(of: page)
            let clips = CEFClipShape.clips(around: page).map { "\($0.rect)" }
            return "card hidden \(card?.isHidden ?? false) anc \(card?.isHiddenOrHasHiddenAncestor ?? false) win \(card?.window != nil) parent \(card?.window?.parent === window) "
                + "super \(card.map { String(describing: $0.superview) } ?? "nil") superHidden \(card?.superview?.isHidden ?? false) frame \(card?.frame ?? .zero) fit \(card?.fittingSize ?? .zero); "
                + "chrome hidden \(chrome.isHidden) anc \(chrome.isHiddenOrHasHiddenAncestor) frame \(chrome.frame); "
                + "page hidden \(page.isHidden) anc \(page.isHiddenOrHasHiddenAncestor) win \(page.window != nil) frame \(page.frame) inWin \(page.convert(page.bounds, to: nil)); "
                + "alpha \(chrome.alphaValue) gated \(String(describing: (chrome as NSView as? PaneFirstPaintGated)?.awaitsFirstPaint)) subviews \(pane.contentHost.subviews.map { "\(type(of: $0)) h\($0.isHidden) a\($0.alphaValue)" }); "
                + "shown visible \(shown.visible) cutouts \(shown.cutouts) clips \(clips); content \(String(describing: pane.content))"
        }

        func tearDown() {
            chrome.hideCookieImportOffer()
            chrome.closePopupPanels()
            window.orderOut(nil)
            window.close()
            page.close()
        }
    }

    @Test func theCardLeavesWithItsTabAndComesBackWithIt() throws {
        let tab = Pane()
        defer { tab.tearDown() }
        let card = try #require(tab.offer())
        #expect(tab.shows(card), "the card shows over its browser tab: \(tab.why(card))")

        let clip = try #require(card.superview, "presented in its overlay clip")
        let other = NSView()
        tab.pane.show(other)
        tab.pane.layoutSubtreeIfNeeded()
        #expect(!tab.shows(card), "another tab of the pane shows: the card is not over it")

        tab.pane.show(tab.chrome)
        tab.pane.layoutSubtreeIfNeeded()
        #expect(tab.shows(card), "its tab shows again, and so does the card: \(tab.why(card))")
        tab.chrome.syncPageOverlays()
        #expect(tab.shows(card), "DIAG after an explicit sync: \(tab.why(card))")
        // Leo, 2026-11-08: "the import cookies from google chrome card flickers sometimes". A card
        // presented again moves its page to a new view, which draws a blank frame at full opacity.
        #expect(card.superview === clip, "it waited hidden in place: the same present, no blank frame")
    }

    /// Cmd-T: the New Tab page draws nothing until it paints, so the browser stays on screen
    /// until then (the pane's paint hold). Once the page shows, the card is gone with the browser.
    @Test func cmdTsNewTabPageShowsWithoutTheCard() throws {
        let tab = Pane()
        defer { tab.tearDown() }
        let card = try #require(tab.offer())
        #expect(tab.shows(card), "the card shows over its browser tab: \(tab.why(card))")
        let page = UnpaintedPage()
        tab.pane.show(page)
        tab.pane.layoutSubtreeIfNeeded()
        #expect(!tab.chrome.isHidden, "the browser stays on screen until the page paints")
        #expect(tab.shows(card), "and its card with it: \(tab.why(card))")
        page.paint()
        tab.pane.layoutSubtreeIfNeeded()
        #expect(tab.chrome.isHidden, "the browser is parked once the page painted")
        #expect(!tab.shows(card), "the New Tab page shows: the card is not over it")
    }

    /// The offer arrives while the New Tab page is about to show (the browsers are found off the
    /// main thread, so the card can come in the middle of Cmd-T).
    @Test func aCardOfferedDuringTheSwitchStaysOffTheNewTabPage() throws {
        let tab = Pane()
        defer { tab.tearDown() }
        let page = UnpaintedPage()
        tab.pane.show(page)
        tab.pane.layoutSubtreeIfNeeded()
        let card = try #require(tab.offer())
        #expect(tab.shows(card), "the browser is still on screen under the hold, and so is its card: \(tab.why(card))")
        page.paint()
        tab.pane.layoutSubtreeIfNeeded()
        #expect(!tab.shows(card), "the New Tab page shows: the card is not over it")
    }
}
