import AppKit
@testable import CmuxNextBrowser
@testable import CmuxNextDesign
import CmuxNextTestSupport
import Foundation
import Testing

/// The input guard of a page an agent drives (`BrowserAgentLeaseBoard.blocksInput`, Lawrence 2026-12-03),
/// from the review of the takeover change: it keeps the person's presses off the page, and nothing else.
/// A release whose press it kept stays off; a release of a later press that went elsewhere reaches its view;
/// tracking events of views around the page (a tab chip, a divider) reach them even over the page.
@MainActor @Suite(.serialized, .closesItsWindows) struct BrowserAgentLeaseInputGuardTests {
    private struct Fixture {
        let board = BrowserAgentLeaseBoard()
        let tab: MockBrowserTab
        let pane = BrowserPaneChrome()
        let chrome: BrowserChromeView
        let window: NSWindow

        init() {
            tab = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://a.example/")))
            tab.load(URL(string: "https://a.example/")!)
            chrome = pane.bind(tab, state: BrowserChromeTabState())
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            chrome.frame = window.contentLayoutRect
            window.contentView = chrome
            chrome.layoutSubtreeIfNeeded()
            board.track(chrome)
            board.set(.init(agent: "a12", session: "s1", agentDrives: true), for: tab.id.rawValue)
        }

        /// The guard's answer for `event`, in this window (as the app asks it for the event's window).
        func blocks(_ event: NSEvent) -> Bool {
            board.blocksInput(event, in: window, keyWindow: window)
        }

        /// The fixture shows the driven page where the guard looks for it.
        func expectPageShown() throws {
            let page = tab.contentView
            try #require(page.window === window, "the page is not in the chrome's window")
            try #require(!chrome.isAwaitingTab, "the chrome waits for its tab")
            let root = try #require(window.contentView?.superview ?? window.contentView)
            let hit = root.hitTest(root.convert(onPage, from: nil))
            try #require(hit.map { $0 === page || $0.isDescendant(of: page) } == true,
                         "the page's middle hits \(hit.map { String(describing: type(of: $0)) } ?? "nothing")")
        }

        func close() {
            window.close()
            pane.drop()
            tab.close()
        }

        /// The middle of the page, in window coordinates.
        var onPage: NSPoint {
            let page = tab.contentView
            return page.convert(NSPoint(x: page.bounds.midX, y: page.bounds.midY), to: nil)
        }

        /// A point in the window off the page (the toolbar above it).
        var offPage: NSPoint {
            let page = tab.contentView.convert(tab.contentView.bounds, to: nil)
            return NSPoint(x: page.midX, y: min(page.maxY + 8, window.contentLayoutRect.maxY - 2))
        }

        func mouse(_ type: NSEvent.EventType, at point: NSPoint) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                               context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }

        /// Lets the overlay render a lease change (it renders on the main actor's next turn after one), at
        /// most a few turns, until `done`.
        func rendered(_ done: () -> Bool) async {
            for _ in 0..<20 where !done() { await Task.yield() }
        }

        func enterExit(_ type: NSEvent.EventType, at point: NSPoint) -> NSEvent {
            NSEvent.enterExitEvent(with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                   context: nil, eventNumber: 0, trackingNumber: 0, userData: nil)!
        }
    }

    @Test func aPressOnTheDrivenPageStaysOffItWithItsRelease() throws {
        let f = Fixture()
        defer { f.close() }
        try f.expectPageShown()
        #expect(f.blocks(f.mouse(.leftMouseDown, at: f.onPage)))
        #expect(f.blocks(f.mouse(.leftMouseUp, at: f.onPage)))
        #expect(!f.blocks(f.mouse(.leftMouseDown, at: f.offPage)), "the toolbar takes its click")
    }

    /// A kept press whose release never came (the button went up over another app) must not swallow the
    /// release of the person's next press elsewhere: that view would see a press with no release.
    @Test func theReleaseOfALaterPressElsewhereReachesItsView() throws {
        let f = Fixture()
        defer { f.close() }
        try f.expectPageShown()
        #expect(f.blocks(f.mouse(.leftMouseDown, at: f.onPage)))
        // Its release went to another app. The next press lands on the toolbar.
        #expect(!f.blocks(f.mouse(.leftMouseDown, at: f.offPage)))
        #expect(!f.blocks(f.mouse(.leftMouseUp, at: f.offPage)),
                "the toolbar's press lost its release")
    }

    /// Entered and exited events belong to their tracking area's view (a tab chip, a divider, the sidebar),
    /// not to the page under the pointer: the chip's exit arrives with the pointer already over the page.
    @Test func trackingEventsOfViewsAroundThePagePass() throws {
        let f = Fixture()
        defer { f.close() }
        try f.expectPageShown()
        #expect(!f.blocks(f.enterExit(.mouseExited, at: f.onPage)),
                "a view's exit over the page was kept from it (its hover stays on)")
        #expect(!f.blocks(f.enterExit(.mouseEntered, at: f.onPage)))
        #expect(f.board.hoveredTab == f.tab.id.rawValue, "the pointer over the driven page still opens its card")
        #expect(f.blocks(f.mouse(.mouseMoved, at: f.onPage)), "the page sees no hover of its own")
    }

    /// The page under the pointer dims while its agent drives it, under the Take over card (Lawrence
    /// 2026-12-04: "overlays on top and dims it if user tries to hover on it"), and its keys stay off it;
    /// the dim goes when the pointer leaves the page.
    @Test func thePageUnderThePointerDimsAndTakesNoKeysWhileTheAgentDrives() async throws {
        let f = Fixture()
        defer { f.close() }
        try f.expectPageShown()
        f.board.follow(f.chrome)
        let border = try #require(f.chrome.pageOverlays.views.lazy.compactMap { $0 as? BrowserAgentLeaseBorder }.first,
                                  "a driven page has no agent overlay")
        #expect(!border.dimmed, "the page dims before the pointer is on it")
        let views = f.chrome.pageOverlays.views
        let card = try #require(BrowserAgentLeasePresenter.card(on: f.chrome), "a driven page has no card")
        let borderIndex = try #require(views.firstIndex { $0 === border })
        let cardIndex = try #require(views.firstIndex { $0 === card })
        #expect(borderIndex < cardIndex, "the dim covers the Take over card")

        #expect(f.blocks(f.mouse(.mouseMoved, at: f.onPage)))
        await f.rendered { border.dimmed }
        #expect(border.dimmed, "the page under the pointer does not dim")
        // A field in the page has the keyboard, as a page's own text field does.
        let field = NSTextField(frame: NSRect(x: 8, y: 8, width: 120, height: 22))
        f.tab.contentView.addSubview(field)
        defer { field.removeFromSuperview() }
        try #require(f.window.makeFirstResponder(field), "the page's field did not take the keyboard")
        let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: f.window.windowNumber,
                                   context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0)!
        #expect(f.blocks(key), "a key reached the page the agent drives")

        #expect(!f.blocks(f.mouse(.mouseMoved, at: f.offPage)))
        await f.rendered { !border.dimmed }
        #expect(!border.dimmed, "the page stays dimmed after the pointer left it")

        // The person switches apps with the pointer on the page: no move tells the guard it left.
        #expect(f.blocks(f.mouse(.mouseMoved, at: f.onPage)))
        await f.rendered { border.dimmed }
        let deactivated = NSEvent.otherEvent(with: .appKitDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                             subtype: NSEvent.EventSubtype.applicationDeactivated.rawValue, data1: 0, data2: 0)!
        #expect(!f.blocks(deactivated), "the app's own deactivation was kept from it")
        await f.rendered { !border.dimmed }
        #expect(!border.dimmed, "the page stays dimmed behind the next app's window")
    }
}

/// The agent's card on its page (`BrowserAgentLeaseCard` on `PageFloatingOverlays`): it opens from the
/// badge (the agent's name) to "a12 is using this tab" and Take Over under the pointer. On cmux-lawrence-2
/// (2026-12-03) its words showed as "i": the card kept the badge's width and the label gave way.
@MainActor @Suite(.serialized, .closesItsWindows, .inTreePagesOff) struct BrowserAgentLeaseCardTests {
    @Test func theCardGrowsToShowItsWholeTextWhenItOpens() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = try #require(window.contentView)
        content.wantsLayer = true
        let page = NSView(frame: content.bounds)
        content.addSubview(page)
        let overlays = PageFloatingOverlays(page: page, notifications: NotificationCenter())
        let card = BrowserAgentLeaseCard()
        defer {
            let panel = WindowOverlayHost.existingHost(for: window)?.panel
            window.close()
            panel?.close()
        }
        overlays.add(card, placement: .topCenter)
        card.show(.init(agent: "a12", color: .systemPink, mode: .badge))
        overlays.sync()
        let badge = card.frame.width
        for mode in [BrowserAgentLeaseCard.Mode.takeOver, .agentWaits] {
            card.show(.init(agent: "a12", color: .systemPink, mode: mode))
            overlays.sync()
            #expect(card.frame.width > badge, "\(mode): the card kept the badge's width")
            // Within one point: the test window is 1x, so the placed frame is whole points and can sit a
            // point under the fitting width (236 for 237 on the fleet, 2026-12-03); a cut label is far narrower.
            #expect(card.frame.width >= card.fittingSize.width - 1, "\(mode): its text was cut (\(card.frame.width) < \(card.fittingSize.width))")
        }
    }
}
