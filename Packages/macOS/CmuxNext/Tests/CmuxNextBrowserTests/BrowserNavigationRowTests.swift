import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextTestSupport
import QuartzCore
import Testing

/// A browser tab's row without Back, Forward and Reload (``BrowserChromeView``'s `navigation: false`), and the move
/// between a row with them and one without (``BrowserChromeView/setShowsNavigation(_:animated:)``). Both rows rest at
/// the same place to the pixel as a row made that way, and a slide ends there. The buttons are a debug switch, off by
/// default (``OmnibarNavigationButtons``): the cases that show them turn it on (``showNavigation(_:)``). The app makes
/// every row with navigation (the New Tab page's too, `BrowserTabRowFieldTests`), so no pane of the app slides.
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

    /// The debug switch for these rows: on, or back at its default (nil).
    static func showNavigation(_ shows: Bool?) {
        TunableStore.shared.activate(file: nil)
        TunableStore.shared.register([OmnibarNavigationButtons.setting.descriptor])
        TunableStore.shared.set(OmnibarNavigationButtons.setting.key, shows.map(TunableValue.bool))
    }

    /// A row without navigation starts its field under the first tab's edge (the strip's end gap), with the buttons
    /// gone, whatever the debug switch says.
    @Test(arguments: [false, true])
    func aRowWithoutNavigationStartsItsFieldAtTheInset(switchOn: Bool) {
        Self.showNavigation(switchOn)
        defer { Self.showNavigation(nil) }
        let (chrome, window) = Self.chrome(navigation: false)
        defer { window.close() }
        let rest = Self.rest(chrome)
        // The inset lies on a device pixel of the window (`OmnibarStyle.fieldInset(scale:)`).
        #expect(abs(rest.field.minX - OmnibarStyle.fieldInset(scale: window.backingScaleFactor)) < 0.01)
        #expect(!rest.groupShown && !chrome.showsNavigation)
    }

    /// The switch is off by default: a row made with navigation hides the buttons and starts its field at the same
    /// inset as a row made without them.
    @Test func withTheSwitchOffARowWithNavigationRestsAsARowWithout() {
        Self.showNavigation(nil)
        #expect(!OmnibarNavigationButtons.shows, "off by default")
        let (made, madeWindow) = Self.chrome(navigation: true)
        defer { madeWindow.close() }
        let (plain, plainWindow) = Self.chrome(navigation: false)
        defer { plainWindow.close() }
        #expect(made.showsNavigation && Self.rest(made) == Self.rest(plain))
    }

    /// Showing and hiding navigation at once ends exactly as a row made with or without it.
    @Test(arguments: [false, true])
    func aChangeAtOnceRestsAsARowMadeThatWay(animated: Bool) async {
        Self.showNavigation(true)
        defer { Self.showNavigation(nil) }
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
        Self.showNavigation(true)
        defer { Self.showNavigation(nil) }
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
    /// its own layout. Between two rows of one kind (two browser tabs) nothing moves.
    @Test func aMorphStartsTheNextRowAsTheRowThatShowed() {
        Self.showNavigation(true)
        defer { Self.showNavigation(nil) }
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
}
