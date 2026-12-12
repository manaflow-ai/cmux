import AppKit
@testable import CmuxNextApp
@testable import CmuxNextBrowser
import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Testing
import WebKit

/// A pane's switch back to a live WebKit tab (`PaneContentView.show`, what `PaneController.showSelected` ends in):
/// the page is told it shows in the switch's turn, and the switch does nothing else to its web view.
///
/// `browser_switch_warm:*:webkit` (the page's own mark: visible and two animation frames ran) read 38 ms against
/// Chromium's 25, and 104 ms on the media page. The page of a tab kept in the window, hidden, was told it shows
/// only after the switch's turn, the work queued behind it, the window's display and the commit. Orders and
/// counts, no stopwatch: the page answers `visible` to a script asked in the switch's turn (WebKit sends a page
/// its messages in order); the web view stays in the window and its size never changes (either costs the page
/// a frame or more: a view back in a window waits for its page, a resized one lays out and paints again).
@MainActor @Suite(.serialized, .timeLimit(.minutes(2)), .closesItsWindows) struct TabSwitchWebKitShownInTurnTests {
    /// The sizes the web view was given during a switch.
    @MainActor final class Watch {
        private(set) var sizes: [CGSize] = []
        private var token: (any NSObjectProtocol)?

        init(_ webView: WKWebView) {
            webView.postsFrameChangedNotifications = true
            token = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: webView, queue: nil) { [weak self, weak webView] _ in
                MainActor.assumeIsolated { if let self, let webView { self.sizes.append(webView.frame.size) } }
            }
        }

        func reset() { sizes = [] }

        func stop() {
            if let token { NotificationCenter.default.removeObserver(token) }
            token = nil
        }
    }

    /// The page's `document.visibilityState`, asked now: the request leaves before this returns, behind whatever
    /// WebKit already sent the page and ahead of whatever it sends later.
    @MainActor final class Asked {
        private var value: String?
        private var done = false

        init(_ webView: WKWebView) {
            webView.evaluateJavaScript("document.visibilityState") { [self] value, _ in
                self.value = value as? String
                self.done = true
            }
        }

        func answer() async -> String? {
            for _ in 0..<400 where !done { try? await Task.sleep(for: .milliseconds(10)) }
            return value
        }
    }

    private func settles(_ tab: WebKitTab, at state: String) async -> Bool {
        for _ in 0..<200 {
            if (try? await tab.evaluate("document.visibilityState", world: .page, gesture: .cmux)) == .string(state) { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return false
    }

    @Test func aSwitchBackTellsThePageInItsTurnAndLeavesTheWebViewAlone() async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.orderOut(nil); window.close() }
        let pane = PaneContentView(stripModel: TabStripModel(tabs: [TabItem(id: TabID("page"), title: "Page"), TabItem(id: TabID("other"), title: "Other")]),
                                   reveal: LaunchReveal(deadline: .zero))
        pane.frame = window.contentLayoutRect
        window.contentView = pane
        window.orderFrontRegardless()
        let tab = WebKitEngine(fileInput: NoFileInput(), stores: .inMemory()).makeWebKitTab()
        defer { tab.close() }
        // A test's window is not on a person's screen (a fleet Mac's session): WebKit would call every page in it
        // hidden. The page's visibility then follows its views alone, as it does on screen.
        // crash-allow: sent only after responds(to:); without it the test's window must be on screen.
        let detection = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
        if tab.webView.responds(to: detection) {
            typealias SetDetection = @convention(c) (AnyObject, Selector, Bool) -> Void
            unsafeBitCast(tab.webView.method(for: detection), to: SetDetection.self)(tab.webView, detection, false)
        }
        let state = BrowserChromeTabState()
        let chrome = pane.browserChrome.bind(tab, state: state)
        defer { pane.browserChrome.drop() }
        pane.show(chrome)
        pane.layoutSubtreeIfNeeded()
        tab.webView.loadHTMLString("<!doctype html><title>switch</title><p>switch</p>", baseURL: URL(string: "https://switch.example/"))
        var loaded = false
        for _ in 0..<600 where !loaded {
            let ready = try? await tab.evaluate("document.readyState === 'complete' && document.title === 'switch'", world: .page, gesture: .cmux)
            loaded = tab.state.url != nil && ready == .bool(true)
            if !loaded { try await Task.sleep(for: .milliseconds(25)) }
        }
        try #require(loaded, "SETUP: the page never loaded")
        try #require(await settles(tab, at: "visible"), "SETUP: the shown page never became visible")
        let watch = Watch(tab.webView)
        defer { watch.stop() }
        let other = NSView()

        for round in 0..<3 {
            pane.show(other)
            pane.layoutSubtreeIfNeeded()
            try #require(await settles(tab, at: "hidden"), "SETUP: the page of the tab behind never heard it hid (round \(round))")
            #expect(tab.webView.window === window, "round \(round): the tab behind left the window")

            watch.reset()
            // The switch back, as `PaneController.showSelected`: the chrome binds the tab, the pane shows the chrome.
            _ = pane.browserChrome.bind(tab, state: state)
            pane.show(chrome)
            let heard = Asked(tab.webView)
            pane.layoutSubtreeIfNeeded()
            #expect(await heard.answer() == "visible", "round \(round): the page was told it shows after the switch's turn, not in it")
            #expect(tab.webView.window === window, "round \(round): the switch took the web view out of the window")
            #expect(watch.sizes.isEmpty, "round \(round): the switch resized the web view: \(watch.sizes)")
        }
    }
}
