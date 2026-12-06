import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextTestSupport
import QuartzCore
import Testing

/// A browser tab's row without Back, Forward and Reload (``BrowserChromeView``'s `navigation: false`), and the move
/// between a row with them and one without (``BrowserChromeView/setShowsNavigation(_:animated:)``). Both rows rest at
/// the same place to the pixel as a row made that way, and a slide ends there. The app makes a browser tab's row with
/// navigation and a New Tab page's without (`BrowserTabRowFieldTests`): a pane that goes between the two slides.
@MainActor @Suite(.serialized, .closesItsWindows) struct BrowserNavigationRowTests {
    struct Rest: Equatable {
        var field: NSRect
        var groupShown: Bool
        var groupAlpha: CGFloat
    }

    static func rest(_ chrome: BrowserChromeView) -> Rest {
        chrome.layoutSubtreeIfNeeded()
        return Rest(field: chrome.addressBar.frame, groupShown: !chrome.navigationGroup.isHidden, groupAlpha: chrome.navigationGroup.alphaValue)
    }

    static func chrome(navigation: Bool) -> (BrowserChromeView, NSWindow) {
        let chrome = BrowserChromeView(tab: ToolbarButtonsStateTests.chromiumTab([]), navigation: navigation)
        return (chrome, ToolbarButtonsStateTests.window(chrome))
    }

    /// A row without navigation starts its field under the first tab's edge (the strip's end gap), with the buttons
    /// gone.
    @Test func aRowWithoutNavigationStartsItsFieldAtTheInset() {
        let (chrome, window) = Self.chrome(navigation: false)
        defer { window.close() }
        let rest = Self.rest(chrome)
        // The inset lies on a device pixel of the window (`OmnibarStyle.fieldInset(scale:)`).
        #expect(abs(rest.field.minX - OmnibarStyle.fieldInset(scale: window.backingScaleFactor)) < 0.01)
        #expect(!rest.groupShown && !chrome.showsNavigation)
    }

    /// Showing and hiding navigation at once ends exactly as a row made with or without it.
    @Test(arguments: [false, true])
    func aChangeAtOnceRestsAsARowMadeThatWay(animated: Bool) async {
        let (made, madeWindow) = Self.chrome(navigation: true)
        defer { madeWindow.close() }
        let withNavigation = Self.rest(made)
        let (plain, plainWindow) = Self.chrome(navigation: false)
        defer { plainWindow.close() }
        let withoutNavigation = Self.rest(plain)
        #expect(withNavigation.field.minX > withoutNavigation.field.minX, "setup: the buttons take room before the field")

        let (chrome, window) = Self.chrome(navigation: false)
        defer { window.close() }
        chrome.setShowsNavigation(true, animated: animated)
        #expect(Self.rest(chrome) == withNavigation, "shown: the field and the buttons rest as a browser tab's row")
        chrome.setShowsNavigation(false, animated: animated)
        // A slide's layout is at its end at once (the render server shows the motion); its group leaves when its fade ends.
        let hidden = Self.rest(chrome)
        #expect(hidden.field == withoutNavigation.field, "hidden: the field rests as the New Tab page's row")
        // Reduce Motion or speed off on the test host: an animated change goes at once too.
        if !animated || !Motion.overlays.animatesMovement(in: window) { #expect(hidden == withoutNavigation) } else { #expect(hidden.groupAlpha == 0) }
    }

    /// An animated change takes its end layout in the same turn (no main-thread step per frame) and shows the move as
    /// additive animations on the field's layers, which end at that layout.
    @Test func aSlideLaysOutItsEndAtOnceAndAnimatesTheField() {
        let (chrome, window) = Self.chrome(navigation: false)
        defer { window.close() }
        let start = Self.rest(chrome).field
        chrome.setShowsNavigation(true, animated: true)
        let end = Self.rest(chrome).field
        #expect(end.minX > start.minX && end.maxX == start.maxX, "the field's leading edge moves; its trailing edge stays")
        guard Motion.overlays.animatesMovement(in: window) else { return } // Reduce Motion on the test host: at once
        let keys = chrome.addressBar.pill.layer?.animationKeys() ?? []
        #expect(keys.contains { $0.hasPrefix("navigation.slide.") }, "the field's background slides: \(keys)")
        let added = chrome.addressBar.pill.layer?.animation(forKey: keys.first { $0.hasPrefix("navigation.slide.") } ?? "")
        #expect((added as? CAPropertyAnimation)?.isAdditive == true, "additive: the slide ends at the layout's frame")
    }

    /// A pane that goes between the two kinds of row morphs: the next row starts as the row that showed, then moves to
    /// its own layout, in both address bar layouts. Between two rows of one kind (two browser tabs) nothing moves.
    @Test(arguments: [OmnibarPlacement.separate, .compact])
    func aMorphStartsTheNextRowAsTheRowThatShowed(layout: OmnibarPlacement) {
        DesignSettings.shared.browserAddressBarLayout = layout
        defer { DesignSettings.shared.browserAddressBarLayout = .separate }
        let (newTab, newTabWindow) = Self.chrome(navigation: false)
        defer { newTabWindow.close() }
        let (browser, browserWindow) = Self.chrome(navigation: true)
        defer { browserWindow.close() }
        let (other, otherWindow) = Self.chrome(navigation: true)
        defer { otherWindow.close() }
        #expect(OmnibarRowMorph(from: browser, to: other) == nil, "two browser tabs: one kind of row")
        #expect(OmnibarRowMorph(from: browser, to: browser) == nil)
        #expect(OmnibarRowMorph(from: nil, to: browser) == nil, "no row before: nothing to start from")
        let morph = OmnibarRowMorph(from: newTab, to: browser)
        #expect(morph != nil)
        #expect(!browser.showsNavigation, "the browser's row starts as the New Tab page's: no navigation")
        morph?.run(in: browser)
        #expect(browser.showsNavigation, "then it moves to its own layout")
    }

    /// A browser tab's chrome, made the default way, shows Back and Forward on screen before the field, in both
    /// address bar layouts, and each one is enabled exactly when the tab's history can go that way
    /// (https://github.com/manaflow-ai/cmux/issues/75210: the buttons went missing behind a switch that was off by default).
    @Test(arguments: [OmnibarPlacement.separate, .compact])
    func aBrowserTabsBackAndForwardShowAndFollowItsHistory(layout: OmnibarPlacement) async {
        DesignSettings.shared.browserAddressBarLayout = layout
        defer { DesignSettings.shared.browserAddressBarLayout = .separate }
        let tab = ToolbarButtonsStateTests.chromiumTab([])
        let chrome = BrowserChromeView(tab: tab)
        let window = ToolbarButtonsStateTests.window(chrome)
        defer { window.close() }
        // The pane offers its tab row, as a pane does: in compact the field moves into it.
        _ = chrome.hosted.rowField.takeTabRowField(BrowserTabRowFieldTests.offer(), from: BrowserTabRowFieldTests.pane)
        defer { _ = chrome.hosted.rowField.takeTabRowField(nil, from: BrowserTabRowFieldTests.pane) }
        chrome.layoutSubtreeIfNeeded()
        #expect(chrome.hosted.rowField.inRow == (layout == .compact), "\(layout): the field is in the tab row only in compact")

        #expect(chrome.showsNavigation && !chrome.navigationGroup.isHidden, "a browser tab's row shows navigation by default")
        for button in [chrome.backButton, chrome.forwardButton] {
            #expect(!button.isHiddenOrHasHiddenAncestor && button.window === window && button.frame.width > 0)
            #expect(chrome.navigationGroup.convert(button.frame, to: chrome).maxX <= chrome.addressBar.frame.minX,
                    "\(layout): the button sits before the address field")
        }
        func buttons() async -> (back: Bool, forward: Bool) {
            await BrowserChromeSharedEdgeTests.settle()
            return (chrome.backButton.isEnabled, chrome.forwardButton.isEnabled)
        }

        #expect(await buttons() == (false, false), "the first page: no history either way")
        tab.load(URL(string: "https://example.org")!)
        #expect(await buttons() == (true, false), "a second page: Back only")
        tab.goBack()
        #expect(await buttons() == (false, true), "back on the first page: Forward only")
        tab.goForward()
        #expect(await buttons() == (true, false), "forward again: Back only")
    }
}
