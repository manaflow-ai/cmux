import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import Testing

/// A Chromium page's gestures come from the app's own input events (`CEFLinkClickTracker`): a
/// mouse down, a key down, and the mouse up that ends a click or a drag, as a WebKit page view
/// counts them. Settings > Menus saves a reordered row on the drag's release; with only the down
/// counted, a drag longer than the write's one-second gesture window was refused ("only you can
/// change your menus").
@MainActor
struct CEFPageGestureTests {
    @Test func aMouseUpOnAPageIsTheirGestureAndStillRecordsTheClick() {
        let tracker = CEFLinkClickTracker()
        var gestures: [Int32] = []
        tracker.onGesture = { browser, _ in gestures.append(browser) }
        tracker.record(.leftMouseDown, on: 7, button: 0, flags: [], timestamp: 1, byPerson: false)
        #expect(gestures == [7], "a press on the page is the person's gesture")
        #expect(tracker.clicks[7] == nil, "a press is no click yet")
        tracker.record(.leftMouseUp, on: 7, button: 0, flags: [.command], timestamp: 2, byPerson: false)
        #expect(gestures == [7, 7], "the release that ends a drag is the person's gesture too")
        #expect(tracker.clicks[7]?.timestamp == 2, "the release is still the page's last click")
        tracker.recordKey(on: 7, delivered: true, byPerson: false)
        #expect(gestures == [7, 7, 7])
    }

    /// A <select>'s popup is a menu Chromium tracks itself; the pick never reaches the event
    /// monitor, and the click that opened it is spent before the page acts on the choice. Settings
    /// > Agents refused every pick ("set needs a click in the page"). The menu closing is the
    /// person's gesture on the key page window; it grants nothing to a window that is no page's.
    @Test func aChoiceInAPopupChromiumShowsIsThePressedPagesGesture() {
        let tracker = CEFLinkClickTracker()
        var gestures: [Int32] = []
        tracker.onGesture = { browser, _ in gestures.append(browser) }
        let popup = NSMenu()
        tracker.recordMenuOpened(popup)
        tracker.recordMenuChoice(popup)
        #expect(gestures.isEmpty, "a menu no press on a page opened is no page's gesture")
        // Settings (page 12) sits on the right of a window whose middle is the chat (page 3); the
        // person clicks the Settings select, and its popup closes on a pick.
        tracker.record(.leftMouseDown, on: 3, button: 0, flags: [], timestamp: 1, byPerson: false)
        tracker.record(.leftMouseDown, on: 12, button: 0, flags: [], timestamp: 2, byPerson: false)
        gestures = []
        tracker.recordMenuOpened(popup)
        tracker.recordMenuChoice(popup)
        #expect(gestures == [12], "the pick counts for the page that was clicked, not the window's middle")
        tracker.recordMenuOpened(popup)
        tracker.forget(opener: 12)
        tracker.recordMenuChoice(popup)
        #expect(gestures == [12], "a closed page's press grants nothing")
        let submenu = NSMenu()
        popup.addItem(withTitle: "read-only", action: nil, keyEquivalent: "").submenu = submenu
        #expect(!CEFLinkClickTracker.inMenuBar(submenu), "a popup's own menu is not the menu bar")
    }

    /// A press in page 5, then one in the sidebar (native, no page's) that opens the sidebar's own
    /// menu: its close refreshed page 5's gesture, which reset that tab's automatic-download count,
    /// so the next download skipped the site's saved Block. A menu credits only the page whose own
    /// input opened it.
    @Test func aMenuOpenedAfterInputElsewhereIsNoPagesGesture() {
        let tracker = CEFLinkClickTracker()
        var gestures: [Int32] = []
        tracker.onGesture = { browser, _ in gestures.append(browser) }
        let sidebarMenu = NSMenu()
        tracker.record(.leftMouseDown, on: 5, button: 0, flags: [], timestamp: 1, byPerson: false)
        tracker.record(.leftMouseUp, on: 5, button: 0, flags: [], timestamp: 2, byPerson: false)
        tracker.recordInputOutsidePages()
        gestures = []
        tracker.recordMenuOpened(sidebarMenu)
        tracker.recordMenuChoice(sidebarMenu)
        #expect(gestures.isEmpty, "a sidebar menu opened after a press elsewhere credits no page")
        // The page's own press opening its <select> still counts, once.
        let select = NSMenu()
        tracker.record(.leftMouseDown, on: 5, button: 0, flags: [], timestamp: 3, byPerson: false)
        gestures = []
        tracker.recordMenuOpened(select)
        tracker.recordMenuChoice(select)
        #expect(gestures == [5], "the page whose press opened the menu gets the pick")
        tracker.recordMenuChoice(select)
        #expect(gestures == [5], "a close with no menu opened since credits no page")
    }

    /// #66860: a page's health listener answers only the presses it receives. The tracker tells
    /// which gestures are those: a mouse down and a key down the page gets; never a release, a
    /// menu's pick, or a key an app shortcut kept.
    @Test func onlyPressesThePageReceivesArePresses() {
        let tracker = CEFLinkClickTracker()
        var presses: [Int32: [Bool]] = [:]
        tracker.onGesture = { browser, press in presses[browser, default: []].append(press) }
        tracker.record(.leftMouseDown, on: 7, button: 0, flags: [], timestamp: 1, byPerson: false)
        tracker.record(.leftMouseUp, on: 7, button: 0, flags: [], timestamp: 2, byPerson: false)
        tracker.record(.rightMouseDown, on: 7, button: 1, flags: [], timestamp: 3, byPerson: false)
        tracker.record(.otherMouseUp, on: 7, button: 2, flags: [], timestamp: 4, byPerson: false)
        tracker.record(.otherMouseDown, on: 7, button: 2, flags: [], timestamp: 5, byPerson: false)
        tracker.record(.otherMouseDown, on: 7, button: 3, flags: [], timestamp: 6, byPerson: false)
        tracker.recordKey(on: 7, delivered: true, byPerson: false)
        tracker.recordKey(on: 7, delivered: false, byPerson: false)
        let select = NSMenu()
        tracker.recordMenuOpened(select)
        tracker.recordMenuChoice(select)
        #expect(presses[7] == [true, false, true, false, true, false, true, false, false])
    }

    /// Chromium shows a page's "Leave site?" only after user activation, so a tab whose page got no input closes
    /// without waiting for the page (`CEFTab.userCloseCanAsk`). What may activate a page is the input Chromium itself
    /// gets: presses and releases over it, a menu's pick, a key it receives. A key the host kept (Cmd-W itself, as the
    /// page has the keyboard) never reaches Chromium: counted, the close's own key made every page one that can ask.
    @Test func onlyInputChromiumGetsMayActivateAPage() {
        let tracker = CEFLinkClickTracker()
        var activated: [Int32] = []
        tracker.onActivation = { activated.append($0) }
        tracker.recordKey(on: 7, delivered: false, byPerson: true)
        #expect(activated.isEmpty, "a key the host kept counted as the page's input")
        tracker.recordKey(on: 7, delivered: true, byPerson: true)
        #expect(activated == [7])
        tracker.record(.leftMouseDown, on: 8, button: 0, flags: [], timestamp: 1, byPerson: true)
        tracker.record(.leftMouseUp, on: 8, button: 0, flags: [], timestamp: 2, byPerson: true)
        #expect(activated == [7, 8, 8])
        let select = NSMenu()
        tracker.recordMenuOpened(select)
        tracker.recordMenuChoice(select)
        #expect(activated == [7, 8, 8, 8], "a pick in the page's own menu is input Chromium gets")
        // Input another process posts (an agent's click) reaches Chromium as well.
        tracker.record(.leftMouseDown, on: 9, button: 0, flags: [], timestamp: 3, byPerson: false)
        #expect(activated.last == 9)
    }

    /// #66860: a key down the event monitor sees was credited to the page under the key window's
    /// middle. In a window split between a chat and Settings that is the other pane's page: it got
    /// the person's typing as its input, never saw a key, and App health reloaded it. A key goes
    /// only to the page Chromium routes it to (``CEFLinkClickTracker/recordKey(on:delivered:byPerson:)``).
    @Test func aKeyIsCreditedToTheRoutedPageNeverTheWindowsMiddle() throws {
        let host = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 800, height: 600), styleMask: [], backing: .buffered, defer: false)
        let page = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 800, height: 600), styleMask: [], backing: .buffered, defer: false)
        host.addChildWindow(page, ordered: .above)
        defer {
            host.removeChildWindow(page)
            page.closeAfterTest()
            host.closeAfterTest()
        }
        let tracker = CEFLinkClickTracker()
        var gestures: [Int32] = []
        tracker.onGesture = { browser, _ in gestures.append(browser) }
        // The middle of the window is page 3's; the person types in page 12.
        let middle = CGRect(x: 200, y: 0, width: 400, height: 600)
        tracker.targets = { [CEFClickTarget(browser: 3, hostWindow: ObjectIdentifier(host), frame: middle)] }
        tracker.record(.leftMouseDown, on: 12, button: 0, flags: [], timestamp: 1, byPerson: false)
        gestures = []
        let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 2,
                                                windowNumber: page.windowNumber, context: nil, characters: "a",
                                                charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0))
        try #require(key.window === page, "the key is in the page window, whose middle is page 3's")
        tracker.record(key)
        #expect(gestures.isEmpty, "the monitor credits a key to no page")
        tracker.recordKey(on: 12, delivered: true, byPerson: false)
        #expect(gestures == [12])
        #expect(tracker.lastPressed == 12, "a menu the key opens is the routed page's")
    }

    @Test func aMiddleMouseUpRecordsTheMiddleLinkGesture() {
        let tracker = CEFLinkClickTracker()
        tracker.record(.otherMouseUp, on: 7, button: 2, flags: [], timestamp: 1, byPerson: false)
        #expect(tracker.clicks[7]?.gesture == .middle)
    }

    /// With in-tree Chromium pages on, the page's view is a subview of the main cmux window (`window.parent == nil`).
    /// Clicks that hit the `CEFInTreePageView` record the page's gesture (so person-only ops like `projectPalette.show`
    /// succeed instead of falling back), while clicks on a native overlay sitting above it credit no page.
    @Test func aClickOnAnInTreePageRecordsItsGestureAndSkipsNativeOverlays() throws {
        let host = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 800, height: 600), styleMask: [], backing: .buffered, defer: false)
        defer { host.closeAfterTest() }
        let content = try #require(host.contentView)
        let container = CEFInTreePageView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        let pageSubview = NSView(frame: container.bounds)
        container.addSubview(pageSubview)
        content.addSubview(container)
        let overlay = NSView(frame: CGRect(x: 0, y: 0, width: 200, height: 600))
        content.addSubview(overlay)

        let tracker = CEFLinkClickTracker()
        var gestures: [Int32] = []
        tracker.onGesture = { browser, _ in gestures.append(browser) }
        let targetFrame = host.convertToScreen(content.convert(container.frame, to: nil))
        tracker.targets = { [CEFClickTarget(browser: 9, hostWindow: ObjectIdentifier(host), frame: targetFrame, inTree: true)] }

        let onPage = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp, location: NSPoint(x: 400, y: 300), modifierFlags: [], timestamp: 10,
            windowNumber: host.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 0
        ))
        tracker.record(onPage)
        #expect(gestures == [9], "clicking inside an in-tree page must record its gesture")
        #expect(tracker.clicks[9]?.timestamp == 10)

        gestures = []
        let onOverlay = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp, location: NSPoint(x: 50, y: 300), modifierFlags: [], timestamp: 11,
            windowNumber: host.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 0
        ))
        tracker.record(onOverlay)
        #expect(gestures.isEmpty, "clicking a native overlay above an in-tree page must not credit the page")
        #expect(tracker.lastPressed == nil)

        // A child-window target (`inTree: false`) in the same host window still ignores clicks with `parent == nil`.
        #expect(CEFLinkClicks.browser(clickedIn: ObjectIdentifier(host), parent: nil,
                                      at: host.convertPoint(toScreen: NSPoint(x: 400, y: 300)),
                                      targets: [CEFClickTarget(browser: 9, hostWindow: ObjectIdentifier(host), frame: targetFrame, inTree: false)],
                                      inTreePageHit: true) == nil)
    }
}
