import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextTestSupport
import Foundation
import Testing
import WebKit

/// A switch back to a live WebKit tab tells its page in the switch's turn (`WebKitTab+ShownInTurn`).
///
/// The bench row `browser_switch_warm:*:webkit` (the page's own mark: visible and two animation frames ran) read
/// 38 ms against Chromium's 25 and Chrome's 24, and 104 ms on the media page: a tab left in the window, hidden, was
/// told it shows only after the switch's turn, the main-thread work queued behind it, the window's display and the
/// commit, where a Chromium page is told in the turn.
///
/// No stopwatch here: an order. WebKit sends a page its messages in the order the app made them, so a script asked
/// for in the turn of the show, after it, answers `visible` only when the page was told it shows before that turn
/// ended; told later, as before, the same script answers `hidden`.
@MainActor @Suite(.serialized, .timeLimit(.minutes(2)), .closesItsWindows) struct WebKitTabShownInTurnTests {
    /// A pane's one browser chrome in a window, with WebKit tabs bound to it by turns.
    @MainActor final class Pane {
        let window: NSWindow
        let host = NSView()
        let pane = BrowserPaneChrome()
        let engine = WebKitEngine(fileInput: NoFileInput(), stores: .inMemory())
        private(set) var tabs: [(tab: WebKitTab, state: BrowserChromeTabState)] = []

        init() {
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: .borderless,
                              backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            host.frame = window.contentView?.bounds ?? .zero
            host.autoresizingMask = [.width, .height]
            window.contentView?.addSubview(host)
            window.orderFrontRegardless()
        }

        /// A new tab with a loaded page, bound to the chrome and so shown.
        func addTab(_ title: String) async throws -> WebKitTab {
            let tab = engine.makeWebKitTab()
            let state = BrowserChromeTabState()
            tabs.append((tab, state))
            WebKitPageVisibilityProbe(tab: tab).followViewsOnly()
            show(tab)
            tab.webView.loadHTMLString("<!doctype html><title>\(title)</title><p>\(title)</p>", baseURL: URL(string: "https://shown.example/"))
            for _ in 0..<600 {
                if tab.state.url != nil,
                   (try? await tab.evaluate("document.readyState === 'complete' && document.title === '\(title)'", world: .page, gesture: .cmux)) == .bool(true) {
                    return tab
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            throw BrowserTabError.timedOut("load")
        }

        /// The switch to `tab`, as `PaneController.showSelected` binds the pane's chrome.
        func show(_ tab: WebKitTab) {
            guard let state = tabs.first(where: { $0.tab === tab })?.state else { return }
            let chrome = pane.bind(tab, state: state)
            if chrome.superview == nil {
                chrome.frame = host.bounds
                chrome.autoresizingMask = [.width, .height]
                host.addSubview(chrome)
            }
            chrome.isHidden = false
        }

        func tearDown() {
            pane.drop()
            for entry in tabs { entry.tab.close() }
            window.orderOut(nil)
            window.close()
        }
    }

    /// A tab whose whole chrome hid (another kind of tab took the pane, `PaneContentView.retire`) and shows again.
    @Test func aTabShownAgainWithItsChromeHearsItInTheTurn() async throws {
        let pane = Pane()
        defer { pane.tearDown() }
        let tab = try await pane.addTab("alone")
        let chrome = try #require(pane.pane.chrome)
        try #require(await WebKitPageVisibilityProbe(tab: tab).settles(at: "visible"), "SETUP: the shown page never became visible")

        for round in 0..<3 {
            chrome.isHidden = true
            try #require(await WebKitPageVisibilityProbe(tab: tab).settles(at: "hidden"), "SETUP: the hidden page never heard it (round \(round))")
            chrome.isHidden = false
            let heard = WebKitPageVisibilityProbe(tab: tab).askInThisTurn()
            #expect(await heard.answer() == "visible", "round \(round): the page was told it shows after the switch's turn, not in it")
        }
    }

    /// A switch between two WebKit tabs of one pane: the chrome stays, the pages trade places in its page area
    /// (`BrowserPageArea`). The tab that comes back hears it in the turn; the one that left is hidden.
    @Test func aSwitchBetweenTwoTabsOfOneChromeTellsTheShownPageInTheTurn() async throws {
        let pane = Pane()
        defer { pane.tearDown() }
        let first = try await pane.addTab("first")
        let second = try await pane.addTab("second")
        try #require(await WebKitPageVisibilityProbe(tab: second).settles(at: "visible"), "SETUP: the shown page never became visible")
        try #require(await WebKitPageVisibilityProbe(tab: first).settles(at: "hidden"), "SETUP: the tab behind never heard it hid")

        for (round, pair) in [(first, second), (second, first), (first, second)].enumerated() {
            let (shown, left) = pair
            pane.show(shown)
            let heard = WebKitPageVisibilityProbe(tab: shown).askInThisTurn()
            #expect(await heard.answer() == "visible", "round \(round): the page was told it shows after the switch's turn, not in it")
            #expect(await WebKitPageVisibilityProbe(tab: left).settles(at: "hidden"), "round \(round): the tab that left stayed visible to its page")
        }
    }

    /// Only a show tells the page: a hide, a view in no window and a closed tab send nothing, and a tab that stays
    /// hidden stays hidden to its page.
    @Test func onlyAShowTellsThePage() async throws {
        let pane = Pane()
        defer { pane.tearDown() }
        let tab = try await pane.addTab("quiet")
        let chrome = try #require(pane.pane.chrome)
        try #require(await WebKitPageVisibilityProbe(tab: tab).settles(at: "visible"), "SETUP: the shown page never became visible")

        chrome.isHidden = true
        tab.pageViewDidUnhide() // its view is still hidden: nothing to tell
        try #require(await WebKitPageVisibilityProbe(tab: tab).settles(at: "hidden"), "the hidden page never heard it")
        try await Task.sleep(for: .milliseconds(200))
        #expect(try await tab.evaluate("document.visibilityState", world: .page, gesture: .cmux) == .string("hidden"), "a hidden tab's page was told it shows")

        chrome.removeFromSuperview()
        chrome.isHidden = false // shown, in no window
        tab.pageViewDidUnhide()
        pane.host.addSubview(chrome)
        #expect(await WebKitPageVisibilityProbe(tab: tab).settles(at: "visible"), "a page back in the window never became visible")
        tab.close()
        tab.pageViewDidUnhide() // closed: no call into a torn-down view
    }
}

/// What a WebKit tab's page was told, read from the page itself.
@MainActor struct WebKitPageVisibilityProbe {
    let tab: WebKitTab

    /// One script's answer, asked now and read later.
    @MainActor final class Asked {
        private var value: String?
        private var done = false

        fileprivate func take(_ answer: String?) {
            value = answer
            done = true
        }

        /// The answer once WebKit delivers it; nil when it never does.
        func answer() async -> String? {
            for _ in 0..<400 where !done { try? await Task.sleep(for: .milliseconds(10)) }
            return value
        }
    }

    /// Asks the page for `document.visibilityState` in this turn: the request leaves before this returns, behind
    /// whatever WebKit already sent the page and ahead of whatever it sends later.
    func askInThisTurn() -> Asked {
        let asked = Asked()
        tab.webView.evaluateJavaScript("document.visibilityState") { value, _ in asked.take(value as? String) }
        return asked
    }

    /// Whether the page reports `state` within a few seconds.
    func settles(at state: String) async -> Bool {
        for _ in 0..<200 {
            if (try? await tab.evaluate("document.visibilityState", world: .page, gesture: .cmux)) == .string(state) { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return false
    }

    /// The page's visibility follows its views, not whether its window is the one on screen: a test's window is
    /// not on a person's screen (a fleet Mac's session, another window over it), and WebKit would call every page
    /// in it hidden.
    func followViewsOnly() {
        // crash-allow: sent only after responds(to:); without it the test's window must be on screen.
        let selector = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
        guard tab.webView.responds(to: selector) else { return }
        typealias SetDetection = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(tab.webView.method(for: selector), to: SetDetection.self)(tab.webView, selector, false)
    }
}
