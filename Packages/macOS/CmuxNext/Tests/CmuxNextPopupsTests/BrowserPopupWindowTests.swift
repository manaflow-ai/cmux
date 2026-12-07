import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
@testable import CmuxNextPopups
import CmuxNextTestSupport
import Foundation
import CmuxNextDesignTestSupport
import Testing

/// Popup windows follow Chrome's `TYPE_POPUP` window on macOS (user,
/// 2026-10-13: "popup windows need parity with chrome"): an independent
/// window with all three traffic lights and the page title, the browser
/// tab's omnibar as its location bar, the requested page size, and no close on Escape or with
/// the opener.
@MainActor @Suite(.designSettingsHeld, .serialized, .closesItsWindows) struct BrowserPopupWindowTests {
    // MARK: Geometry (Blink `create_window.cc`, `WindowSizer`, `AdjustToFit`)

    private let screen = CGRect(x: 0, y: 0, width: 1440, height: 875)
    private let opener = CGRect(x: 200, y: 100, width: 1000, height: 700)
    private let chrome: CGFloat = 62

    private func frame(_ request: BrowserPopupRequest, fallback: CGSize? = nil) -> CGRect {
        BrowserPopupWindowGeometry.frame(for: request, opener: opener, fallbackContent: fallback ?? opener.size,
                                         visibleFrame: screen, primaryHeight: 900, chromeHeight: chrome)
    }

    @Test func theRequestedSizeIsThePageSize() {
        let placed = frame(BrowserPopupRequest(size: CGSize(width: 500, height: 400)))
        #expect(placed.size == CGSize(width: 500, height: 400 + chrome), "the window adds its title bar and location bar")
    }

    @Test func aSizeBelowBlinksMinimumIsRaisedTo100() {
        let placed = frame(BrowserPopupRequest(size: CGSize(width: 40, height: 10)))
        #expect(placed.size == CGSize(width: 100, height: 100 + chrome))
    }

    @Test func withoutAPositionItOpens22PointsFromTheOpenersTopLeft() {
        let placed = frame(BrowserPopupRequest(size: CGSize(width: 500, height: 400)))
        #expect(placed.minX == opener.minX + 22)
        #expect(placed.maxY == opener.maxY - 22)
    }

    @Test func leftAndTopPlaceTheWindowsTopLeftCorner() {
        let placed = frame(BrowserPopupRequest(size: CGSize(width: 500, height: 400), origin: CGPoint(x: 300, y: 150)))
        #expect(placed.minX == 300)
        let top: CGFloat = 900 - 150
        #expect(abs(placed.maxY - top) < 0.001, "measured from the primary display's top")
    }

    @Test func chromiumsMadeUpCornerPositionCascadesFromTheOpener() {
        // Chromium reports the work area's top-left (0, 900 - 875) when the page gave no position.
        let made = BrowserPopupRequest(size: CGSize(width: 500, height: 400), origin: CGPoint(x: 0, y: 25))
        let request = BrowserPopupWindowGeometry.droppingChromiumDefaultOrigin(made, visibleFrame: screen, primaryHeight: 900)
        #expect(request.origin == nil)
        let placed = frame(request)
        #expect(placed.minX == opener.minX + 22)
        let given = BrowserPopupRequest(size: CGSize(width: 500, height: 400), origin: CGPoint(x: 300, y: 150))
        #expect(BrowserPopupWindowGeometry.droppingChromiumDefaultOrigin(given, visibleFrame: screen, primaryHeight: 900) == given)
    }

    @Test func aMissingSizeTakesTheOpenerWindowsSize() {
        let placed = frame(BrowserPopupRequest(size: .zero), fallback: CGSize(width: 800, height: 500))
        #expect(placed.size == CGSize(width: 800, height: 500 + chrome))
    }

    @Test func theWindowFitsTheVisibleScreenWithoutAMargin() {
        let tooLarge = frame(BrowserPopupRequest(size: CGSize(width: 4000, height: 3000)))
        #expect(tooLarge == screen, "shrunk to the work area, no margin (gfx::Rect::AdjustToFit)")
        let offRight = frame(BrowserPopupRequest(size: CGSize(width: 500, height: 400), origin: CGPoint(x: 1300, y: 150)))
        #expect(offRight.maxX == screen.maxX, "moved back inside, not re-centered")
        #expect(offRight.width == 500)
    }

    // MARK: Window

    private func makeOpener() -> NSWindow {
        let window = NSWindow(contentRect: opener, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    private func open(_ url: String, request: BrowserPopupRequest = BrowserPopupRequest(size: CGSize(width: 480, height: 360)))
        -> (BrowserPopupWindows, MockBrowserTab, BrowserPopupWindow, NSWindow) {
        let popups = BrowserPopupWindows(activeLook: nil)
        popups.ordersWindowsIn = false
        let tab = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: url)))
        let opener = makeOpener()
        popups.open(tab, request: request, from: opener, openerKey: "tab_opener")
        return (popups, tab, popups.window(for: tab)!, opener)
    }

    @Test func aPopupIsAWindowOfItsOwnWithAllThreeTrafficLights() {
        let (popups, _, window, opener) = open("https://accounts.example.com/signin")
        defer { popups.closeAll() }
        #expect(window.parent == nil, "not a child of the opener's window")
        #expect(opener.childWindows?.contains(window) != true)
        #expect(!(window is NSPanel))
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            let shown = window.standardWindowButton(button).map { !$0.isHidden } ?? false
            #expect(shown, "traffic light \(button.rawValue) shows")
        }
        #expect(window.styleMask.contains(.miniaturizable))
        #expect(window.titleVisibility == .visible)
        #expect(window.collectionBehavior.contains(.fullScreenPrimary))
        #expect(!window.isExcludedFromWindowsMenu, "listed in the Window menu like any browser window")
    }

    @Test func overAFullScreenOpenerThePopupFloatsInItsSpaceInsteadOfTakingANewOne() {
        let over = BrowserPopupWindow.collectionBehavior(openerIsFullScreen: true)
        #expect(over.contains(.fullScreenAuxiliary), "joins the opener's full-screen Space")
        #expect(!over.contains(.fullScreenPrimary), "a primary window would open in a full-screen Space of its own")
        let (popups, _, window, _) = open("https://example.com/pay")
        defer { popups.closeAll() }
        #expect(window.collectionBehavior == BrowserPopupWindow.collectionBehavior(openerIsFullScreen: false))
    }

    @Test func thePageGetsTheSizeItAskedFor() {
        let (popups, _, window, _) = open("https://example.com", request: BrowserPopupRequest(size: CGSize(width: 480, height: 360)))
        defer { popups.closeAll() }
        window.contentView?.layoutSubtreeIfNeeded()
        let page = window.page.contentView
        #expect(page.frame.size == CGSize(width: 480, height: 360))
    }

    /// The popup's location row is the window's own, not a pane's toolbar: no tab strip sits above it and no pane outline
    /// borders it, so the bar starts at the row's top (the window's `omnibarTopGap` under the title bar) with none of the
    /// pane chrome's gaps, and fits the row. Default's Chrome omnibar row (6 pt above and below) with an outlined pane style
    /// (Card Outlined) once pushed the bar past the row, across the separator and into the page.
    @Test func theLocationBarStartsAtItsRowsTopWithNoPaneGaps() {
        let design = DesignSettings.shared
        let saved = (design.densityTokens, design.chromeStyle)
        defer { (design.densityTokens, design.chromeStyle) = saved }
        design.densityTokens = DensityPreset.cozy.tokens
        design.chromeStyle = .cardOutlined
        let (popups, _, window, _) = open("https://example.com")
        defer { popups.closeAll() }
        window.contentView?.layoutSubtreeIfNeeded()
        let row = window.locationBar
        let bar = row.convert(window.addressBar.bounds, from: window.addressBar)
        let above = row.isFlipped ? bar.minY : row.bounds.maxY - bar.maxY
        let below = row.bounds.height - bar.height - above
        // The bar is a tab tall (#74486, Lucas 2026-12-04: "the search bar is the same height as the new tab").
        #expect(bar.height == Metrics.tabHeight, "Default's bar is \(bar.height) pt, its tab \(Metrics.tabHeight) pt")
        #expect(above >= 0 && below >= 0, "the bar leaves its \(row.bounds.height) pt row: \(above) pt above, \(below) pt below")
        #expect(above == 0, "the bar starts \(above) pt under its row's top")
        // No tab strip sits above the popup's row, so the open suggestion card does not reach above the bar into the title bar.
        #expect(OmnibarStyle.cardTopOutset(bar: window.addressBar) == 0, "the card reaches \(OmnibarStyle.cardTopOutset(bar: window.addressBar)) pt above the bar")
    }

    @Test func theTitleIsThePageTitleElseTheAddress() {
        #expect(BrowserPopupWindow.title(for: BrowserTabState(url: URL(string: "https://a.example.com/x"), title: "Sign in")) == "Sign in")
        #expect(BrowserPopupWindow.title(for: BrowserTabState(url: URL(string: "https://www.example.com/login"), title: " ")) == "example.com/login")
        #expect(BrowserPopupWindow.title(for: BrowserTabState()) == "Untitled", "loads from this module's Popups table")
    }

    @Test func theTitleFollowsThePage() async throws {
        let (popups, tab, window, _) = open("https://accounts.example.com/signin")
        defer { popups.closeAll() }
        tab.simulate(.titleChanged("Sign in - Example"))
        try await waitUntil { window.title == "Sign in - Example" }
        #expect(window.title == "Sign in - Example")
    }

    @Test func theLocationBarShowsTheAddressAsTheTabOmnibarDoes() async throws {
        let (popups, tab, window, _) = open("http://insecure.example.com/pay?id=1")
        defer { popups.closeAll() }
        tab.simulate(.securityChanged(.insecure))
        try await waitUntil { window.addressBar.displayedText == "http://insecure.example.com/pay?id=1" }
        #expect(window.addressBar.displayedText == "http://insecure.example.com/pay?id=1", "http:// stays, as in the omnibox")
        #expect(window.isToolbarShown)
        tab.load(URL(string: "https://www.example.com/done")!)
        try await waitUntil { window.addressBar.displayedText == "example.com/done" }
        #expect(window.addressBar.displayedText == "example.com/done")
    }

    // MARK: One omnibar (user, 2026-10-19: "omnibar for popover web windows need to reuse the same omnibar code")

    /// Every view under `view`, depth first.
    private func descendants(of view: NSView?) -> [NSView] {
        guard let view else { return [] }
        return view.subviews + view.subviews.flatMap { descendants(of: $0) }
    }

    @Test func theLocationBarIsTheTabsOmnibar() {
        let (popups, _, window, _) = open("https://accounts.example.com/signin")
        defer { popups.closeAll() }
        let bars = descendants(of: window.contentView).compactMap { $0 as? AddressBarView }
        #expect(bars.count == 1, "the popup shows the browser tab's omnibar (AddressBarView), not a copy")
        // The window's chrome (everything but the page's own view tree).
        let page = window.page.contentView
        let otherFields = descendants(of: window.contentView).filter { view in
            view is NSTextField && !view.isDescendant(of: page) && !bars.contains { view.isDescendant(of: $0) }
        }
        #expect(otherFields.isEmpty, "no second address field beside the omnibar: \(otherFields)")
    }

    @Test func theLocationIconDragsThePageWithItsTitle() async throws {
        let (popups, tab, window, _) = open("https://accounts.example.com/signin")
        defer { popups.closeAll() }
        tab.simulate(.titleChanged("Sign in - Example"))
        try await waitUntil { tab.state.title == "Sign in - Example" }
        #expect(window.addressBar.pageTitle?() == "Sign in - Example", "a dragged popup link is named after its page, as a tab's is")
    }

    @Test func typingAnAddressInAPagePopupLoadsItInThePopup() async throws {
        let (popups, tab, window, _) = open("https://accounts.example.com/signin")
        defer { popups.closeAll() }
        let bar = try #require(descendants(of: window.contentView).compactMap { $0 as? AddressBarView }.first)
        #expect(bar.debugTypeAndCommit("https://www.example.org/next"))
        try await waitUntil { tab.state.url?.absoluteString == "https://www.example.org/next" }
        #expect(tab.state.url?.absoluteString == "https://www.example.org/next", "Return loads the typed address in the popup's page, as in a tab")
    }

    @Test func aSignInWindowsOmnibarIsReadOnly() async throws {
        let tab = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://accounts.example.com/signin")))
        let window = BrowserPopupWindow(page: tab, frame: CGRect(x: 0, y: 0, width: 480, height: 600), readOnlyAddress: true, activeLook: nil)
        defer { window.close() }
        let bars = descendants(of: window.contentView).compactMap { $0 as? AddressBarView }
        #expect(bars.count == 1, "the same omnibar view, read-only")
        #expect(window.addressBar.isReadOnly)
        _ = window.addressBar.debugTypeAndCommit("https://evil.example.net/")
        #expect(tab.state.url?.absoluteString == "https://accounts.example.com/signin", "typing and Return never navigate a sign-in window")
        #expect(!window.addressBar.commit(.newForegroundTab), "no Cmd-Return either")
    }

    /// A sign-in that moved on to a provider's page (probe 46222081695: "Continue with GitHub", then no way back to
    /// Email & Password) gets back to the service's own sign-in choices: a Back button, and Cmd-[ / Cmd-].
    @Test func aSignInWindowGoesBackFromAProvidersPageToTheSignInChoices() async throws {
        let signIn = URL(string: "https://cmux.example.com/sign-in")!
        let provider = URL(string: "https://github.com/login/oauth/authorize?client_id=x")!
        let tab = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: signIn))
        let window = BrowserPopupWindow(page: tab, frame: CGRect(x: 0, y: 0, width: 480, height: 600), readOnlyAddress: true, activeLook: nil)
        defer { window.close() }
        let back = try #require(window.locationBar.backButton, "a sign-in window has Back")
        #expect(back.accessibilityIdentifier() == OmnibarToolbarView.backIdentifier)
        try await waitUntil { tab.state.url == signIn }
        #expect(!back.isEnabled, "nothing to go back to on the first page")
        tab.load(provider)
        try await waitUntil { back.isEnabled }
        back.performClick(nil)
        try await waitUntil { tab.state.url == signIn }
        #expect(tab.state.url == signIn, "Back returns to the sign-in choices")
        let forward = try forwardButton(window)
        try await waitUntil { forward.isEnabled }
        #expect(window.performNavigationKey(try key("]")))
        try await waitUntil { tab.state.url == provider }
        #expect(window.performNavigationKey(try key("[")), "Cmd-[ goes back too")
        try await waitUntil { tab.state.url == signIn }
        #expect(tab.state.url == signIn)
    }

    @Test func aPagesPopupHasNoNavigationButtonsButTakesCmdBracket() async throws {
        let (popups, tab, window, _) = open("https://accounts.example.com/signin")
        defer { popups.closeAll() }
        #expect(window.locationBar.backButton == nil, "a page's popup keeps Chrome's location-only toolbar")
        tab.load(URL(string: "https://accounts.example.com/next")!)
        try await waitUntil { tab.state.canGoBack }
        #expect(window.performNavigationKey(try key("[")))
        try await waitUntil { tab.state.url?.absoluteString == "https://accounts.example.com/signin" }
        #expect(tab.state.url?.absoluteString == "https://accounts.example.com/signin")
    }

    /// The key router's resolved actions for a key in a popup (or its Chromium page window) act on the popup.
    @Test func theKeyRoutersBrowserActionsMoveThePopupsPage() async throws {
        let tab = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://cmux.example.com/sign-in")))
        let window = BrowserPopupWindow(page: tab, frame: CGRect(x: 0, y: 0, width: 480, height: 600), readOnlyAddress: true, activeLook: nil)
        defer { window.close() }
        #expect(BrowserPopupWindow.containing(window) === window)
        tab.load(URL(string: "https://accounts.google.com/o/oauth2/auth")!)
        try await waitUntil { tab.state.canGoBack }
        #expect(window.perform(command: "browserBack"))
        try await waitUntil { tab.state.url?.host() == "cmux.example.com" }
        #expect(tab.state.url?.host() == "cmux.example.com")
        #expect(window.perform(command: "browserReload"))
        #expect(tab.commands.contains(.reload))
        #expect(!window.perform(command: "newTab"), "other actions go on as before")
    }

    @Test func onlyCmdBracketsAreHistoryKeys() {
        #expect(BrowserPopupWindow.navigationKey(characters: "[", modifiers: .command) == .back)
        #expect(BrowserPopupWindow.navigationKey(characters: "]", modifiers: .command) == .forward)
        #expect(BrowserPopupWindow.navigationKey(characters: "[", modifiers: [.command, .shift]) == nil, "Cmd-Shift-[ is the previous tab")
        #expect(BrowserPopupWindow.navigationKey(characters: "[", modifiers: []) == nil, "a typed bracket is text")
        #expect(BrowserPopupWindow.navigationKey(characters: "l", modifiers: .command) == nil)
    }

    private func forwardButton(_ window: BrowserPopupWindow) throws -> NSButton {
        try #require(descendants(of: window.contentView).compactMap { $0 as? NSButton }.first { $0.accessibilityIdentifier() == OmnibarToolbarView.forwardIdentifier })
    }

    private func key(_ characters: String) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil,
                                      characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 0))
    }

    @Test func aModifiedCommitInAPopupOpensANewTabThroughThePagesHost() throws {
        let (popups, tab, window, _) = open("https://accounts.example.com/signin")
        defer { popups.closeAll() }
        let host = IntentRecorder()
        tab.delegate = host
        #expect(window.addressBar.debugTypeAndCommit("https://www.example.org/docs", commit: false))
        #expect(window.addressBar.commit(.newBackgroundTab))
        #expect(tab.state.url?.absoluteString == "https://accounts.example.com/signin", "the popup keeps its page")
        let opened = try #require(host.urls.first)
        #expect(opened.0.absoluteString == "https://www.example.org/docs")
        #expect(opened.1 == .backgroundTab)
    }

    // MARK: Chrome omnibar keys and sessions in a popup (PARITY.md)

    @Test func cmdLFocusesThePopupOmnibarWithTheAddressSelected() throws {
        let (popups, _, window, _) = open("https://accounts.example.com/signin")
        defer { popups.closeAll() }
        #expect(!window.addressBar.isEditing)
        window.focusAddressBar()
        #expect(window.addressBar.isEditing, "Cmd-L puts the keyboard in the popup's omnibar")
        let editor = try #require(window.firstResponder as? NSTextView)
        #expect(editor.selectedRange() == NSRange(location: 0, length: (editor.string as NSString).length), "the whole address is selected")
    }

    /// A popup opens with the keyboard in its page, not its omnibar with the address selected (a deck's presenter
    /// window showed its whole address highlighted, 2026-11-22).
    @Test func aPopupOpensWithThePageAsItsFirstResponder() {
        let (popups, _, window, _) = open("https://example.com/deck.html")
        defer { popups.closeAll() }
        #expect(window.initialFirstResponder === window.page.contentView)
        window.makeFirstResponder(window.initialFirstResponder)
        #expect(!window.addressBar.isEditing)
    }

    @Test func aSignInWindowTakesCmdL() {
        let tab = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://accounts.example.com/signin")))
        let window = BrowserPopupWindow(page: tab, frame: CGRect(x: 0, y: 0, width: 480, height: 600), readOnlyAddress: true, activeLook: nil)
        defer { window.close() }
        window.focusAddressBar()
        #expect(window.addressBar.isEditing, "the address can still be selected and copied")
        #expect(window.addressBar.isReadOnly)
    }

    @Test func anExtensionKeywordInAPopupGoesToTheExtension() throws {
        let (popups, tab, window, _) = open("https://accounts.example.com/signin")
        defer { popups.closeAll() }
        tab.omniboxKeywordsFake = [OmnibarKeyword(extensionID: "ext.notes", keyword: "nt", name: "Notes")]
        #expect(window.addressBar.debugTypeAndCommit("nt buy milk"))
        let entered = try #require(tab.enteredOmniboxKeywords.first)
        #expect(entered.extensionID == "ext.notes")
        #expect(entered.text == "buy milk")
        #expect(!tab.commands.contains { if case .load(let url) = $0 { url.host() != "accounts.example.com" } else { false } },
                "the popup's page loads nothing")
    }

    @Test func aTypedHostThatRefusesHTTPSLoadsOverHTTPInAPopup() async throws {
        let (popups, tab, window, _) = open("https://accounts.example.com/signin")
        defer { popups.closeAll() }
        tab.completesNavigationsImmediately = false
        #expect(window.addressBar.debugTypeAndCommit("example.com"))
        let https = try #require(tab.commands.compactMap { if case .load(let url) = $0, url.host() == "example.com" { url } else { nil } }.last)
        #expect(https.scheme == "https")
        let id = tab.makeNavigationID()
        tab.simulate(.started(id, url: https))
        tab.simulate(.failed(id, BrowserLoadError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost, message: "", failingURL: https)))
        func loadedHTTP() -> Bool { tab.commands.contains { if case .load(let url) = $0 { url.scheme == "http" && url.host() == "example.com" } else { false } } }
        try await waitUntil(loadedHTTP)
        #expect(loadedHTTP(), "the popup omnibar falls back to http as a tab's does")
    }

    @Test func fullscreenHidesTheLocationBar() {
        let (popups, _, window, _) = open("https://example.com")
        defer { popups.closeAll() }
        window.showToolbar(false)
        #expect(!window.isToolbarShown)
        window.showToolbar(true)
        #expect(window.isToolbarShown)
    }

    @Test func escapeStopsALoadAndNeverClosesThePopup() {
        let (popups, tab, window, _) = open("https://example.com")
        defer { popups.closeAll() }
        tab.completesNavigationsImmediately = false
        tab.load(URL(string: "https://example.com/slow")!)
        #expect(popups.handle(tab, .unhandledEscape))
        window.cancelOperation(nil)
        #expect(popups.owns(tab), "still open")
        #expect(!tab.isClosed)
        #expect(tab.commands.contains(.stop), "Escape stopped the load")
    }

    @Test func thePopupStaysOpenWhenItsOpenerWindowCloses() {
        let (popups, tab, _, opener) = open("https://example.com")
        defer { popups.closeAll() }
        opener.close()
        #expect(popups.owns(tab))
        #expect(!tab.isClosed)
    }

    @Test func windowCloseClosesThePopupAndItsPage() {
        let (popups, tab, _, _) = open("https://example.com")
        #expect(popups.handle(tab, .close))
        #expect(!popups.owns(tab))
        #expect(tab.isClosed)
    }

    /// CMUX-1257: the close fade showed the in-tree page for about 300 ms after the popup closed.
    @Test func everyCloseTakesTheWindowAwayWithNoFade() {
        let (popups, tab, window, _) = open("https://example.com")
        window.animationBehavior = .documentWindow // as with motion on
        #expect(popups.handle(tab, .close))
        #expect(window.animationBehavior == .none, "window.close(): no close fade")
        let (other, otherTab, closed, _) = open("https://example.com")
        closed.animationBehavior = .documentWindow
        closed.close() // the close button's and Cmd-W's path
        #expect(closed.animationBehavior == .none, "the close button: no close fade")
        #expect(otherTab.isClosed)
        other.closeAll()
    }

    /// CMUX-1257: extension popout child page windows are ordered out with no fade before `super.close()` so they never
    /// linger floating while Chromium processes the async browser close.
    @Test func closeOrdersOutAttachedChildWindowsWithNoFade() {
        let (popups, _, window, _) = open("https://example.com")
        let child = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 240), styleMask: .borderless, backing: .buffered, defer: true)
        child.isReleasedWhenClosed = false
        child.animationBehavior = .documentWindow
        window.addChildWindow(child, ordered: .above)
        window.close()
        #expect(child.animationBehavior == .none)
        #expect(!child.isVisible)
        child.close()
        popups.closeAll()
    }

    /// CMUX-1255: becoming key focuses the popup's page unless the omnibar holds focus or `focusAddressBar()` drove it.
    @Test func becomeKeyFocusesPageWhenAddressBarIsNotFocused() {
        let (popups, tab, window, _) = open("https://example.com")
        defer { popups.closeAll() }
        let before = tab.commands.count
        window.becomeKey()
        #expect(tab.commands.dropFirst(before).last == .focus(true), "becoming key must forward keyboard focus to the popup page")
    }

    @Test func aPopupsOwnPopupIsAnotherPopupWindowOfTheSameOpenerTab() throws {
        let (popups, tab, window, _) = open("https://example.com")
        defer { popups.closeAll() }
        let child = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://example.com/child")))
        #expect(popups.handle(tab, .openPopup(child, BrowserPopupRequest(size: CGSize(width: 300, height: 200)))))
        let nested = try #require(popups.window(for: child))
        #expect(nested !== window)
        #expect(nested.parent == nil)
        #expect(popups.openerKey(of: child) == "tab_opener")
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

/// Records the `.openURL` intents a page asks of its host.
private final class IntentRecorder: BrowserTabDelegate {
    var urls: [(URL, BrowserNewTabDisposition)] = []

    func browserTab(_ tab: any BrowserTab, didRequest intent: BrowserTabIntent) {
        if case .openURL(let url, let disposition) = intent { urls.append((url, disposition)) }
    }
}
