import AppKit
import CmuxNextPagesTestSupport
import CmuxNextTestSupport
import Testing
@testable import CmuxNextAgentPane
@testable import CmuxNextPages

/// Leo, after a relaunch (paraphrased): the loading after restarting is really bad. A relaunched chat's picture went
/// at the page's paint report, and Chromium's page joined the window only after that report: frames of an empty pane
/// between the picture and the chat (2026-11-30). The picture goes once the page's frames reach the window in place
/// (`AgentPaneView.whenPageShown`, what `AgentTabContent.drawLastPage` clears the picture at).
@Suite(.serialized, .closesItsWindows)
@MainActor
struct AgentPanePageShownTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private func pane() async throws -> (AgentPaneView, FakeChromiumPage, NSWindow) {
        _ = NSApplication.shared
        let file = try #require(AgentPageTestRoot.page)
        let hosting = FakeChromiumHosting()
        let view = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost(), sessionId: "relaunched-chat"),
                                              source: .bundled(file), pageHost: true, testRoot: true, chromium: hosting))
        let page = try #require(view.page)
        await page.chromiumStart?.value
        let chromium = try #require(hosting.made.first)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: .titled,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        try #require(view.debugShowsChromium, "the page shows in Chromium")
        return (view, chromium, window)
    }

    private func waitUntil(_ limit: Duration, _ done: () -> Bool) async throws {
        let clock = ContinuousClock()
        let end = clock.now + limit
        while !done(), clock.now < end { try await Task.sleep(for: .milliseconds(10)) }
    }

    /// A paint before the page's frames reach the window (Chromium holds it out: detached, outside the window) does
    /// not clear the picture; the frames once they do, do.
    @Test(.timeLimit(.minutes(1)))
    func aPaintBeforeThePageIsWindowedDoesNotClearThePicture() async throws {
        let (view, chromium, window) = try await pane()
        defer { view.page?.close(); window.close() }
        chromium.drawsInWindow = false
        var cleared = false
        view.whenPageShown(limit: .seconds(30)) { cleared = true }
        view.model.markPainted()
        try await waitUntil(.milliseconds(400)) { cleared }
        #expect(!cleared, "the page's paint cleared the picture before its frames reached the window")
        chromium.drawsInWindow = true
        try await waitUntil(.seconds(10)) { cleared }
        #expect(cleared, "the picture stayed after the page's frames reached the window")
    }

    /// A page held outside the window (``AgentPaneView/holdPageAway(moved:)``'s away offset) is not in place: its
    /// frames do not clear the picture until it is back.
    @Test(.timeLimit(.minutes(1)))
    func aPageHeldAwayDoesNotClearThePicture() async throws {
        let (view, _, window) = try await pane()
        defer { view.page?.close(); window.close() }
        view.model.markPainted()
        try await waitUntil(.seconds(10)) { view.loadingView.superview == nil }
        view.holdsPageAway = true
        var cleared = false
        view.whenPageDrawsInPlace(limit: .seconds(30)) { cleared = true }
        try await waitUntil(.milliseconds(400)) { cleared }
        #expect(!cleared, "frames of a page held away cleared the picture")
        view.holdsPageAway = false
        try await waitUntil(.seconds(10)) { cleared }
        #expect(cleared)
    }

    /// A WebKit page that painted while it did not show yet (at alpha 0, as under its loading state before the fade)
    /// does not clear the picture; its frames once it shows do. Before, a WebKit page cleared it at the paint report,
    /// and the bare ground showed for 3 to 4 frames of a relaunch (cmux#68720's frames, 2026-11-30).
    @Test(.timeLimit(.minutes(1)))
    func aWebKitPageThatDoesNotShowYetDoesNotClearThePicture() async throws {
        _ = NSApplication.shared
        let file = try #require(AgentPageTestRoot.page)
        let view = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost(), sessionId: "relaunched-chat"),
                                              source: .bundled(file), pageHost: true, testRoot: true, chromium: nil))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        view.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        window.contentView = view
        window.orderFrontRegardless()
        view.layoutSubtreeIfNeeded()
        defer { view.page?.close(); window.close() }
        try #require(view.page != nil && !view.debugShowsChromium, "the page shows in WebKit")
        view.model.markPainted()
        try await waitUntil(.seconds(10)) { view.loadingView.superview == nil }
        view.pageContent.alphaValue = 0
        var cleared = false
        view.whenPageDrawsInPlace(limit: .seconds(30)) { cleared = true }
        try await waitUntil(.milliseconds(400)) { cleared }
        #expect(!cleared, "a WebKit page that did not show yet cleared the picture")
        view.pageContent.alphaValue = 1
        try await waitUntil(.seconds(10)) { cleared }
        #expect(cleared, "the picture stayed after the WebKit page showed")
    }

    /// A WebKit page over a picture of its chat (a relaunch) tells the picture to come up over it as it shows, before
    /// it does: it showed before its first frame there, white over the whole pane above the picture below it (5 frames
    /// of a relaunch, 2026-11-30, cmux#68720's frames). Once it shows, at once; once the picture went, never.
    @Test(.timeLimit(.minutes(1)))
    func aWebKitPageOverAPictureRaisesItAsItShows() async throws {
        _ = NSApplication.shared
        let file = try #require(AgentPageTestRoot.page)
        let view = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost(), sessionId: "relaunched-chat"),
                                              source: .bundled(file), pageHost: true, testRoot: true, chromium: nil))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        view.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        window.contentView = view
        window.orderFrontRegardless()
        view.layoutSubtreeIfNeeded()
        defer { view.page?.close(); window.close() }
        try #require(view.page != nil && !view.debugShowsChromium, "the page shows in WebKit")
        view.standOverPicture()
        var alphaAtRaise: CGFloat?
        view.whenPageShowsOverPicture { [weak view] in alphaAtRaise = view?.pageContent.alphaValue }
        #expect(alphaAtRaise == nil, "the picture came up before the page showed")
        view.model.markPainted()
        try await waitUntil(.seconds(10)) { view.loadingView.superview == nil }
        #expect(alphaAtRaise == 0, "the picture did not come up over the page before it showed")
        #expect(view.pageContent.alphaValue == 1)
        var raisedNow = false
        view.whenPageShowsOverPicture { raisedNow = true }
        #expect(raisedNow, "a page that already shows did not raise the picture at once")
        view.pictureBelowWent()
        var raisedAfter = false
        view.whenPageShowsOverPicture { raisedAfter = true }
        #expect(!raisedAfter, "a picture that went came up again")
    }

    /// A page that never shows in place gives the picture up at the bound all the same.
    @Test(.timeLimit(.minutes(1)))
    func thePictureGoesAtTheBoundAllTheSame() async throws {
        let (view, chromium, window) = try await pane()
        defer { view.page?.close(); window.close() }
        chromium.drawsInWindow = false
        var cleared = false
        view.whenPageShown(limit: .milliseconds(300)) { cleared = true }
        view.model.markPainted()
        try await waitUntil(.seconds(10)) { cleared }
        #expect(cleared, "the picture outlived its bound")
    }

    /// `clearPictureWhenShown` must not start its fallback timer from `loadingView.whenRevealed`
    /// when `loadingView` is not mounted and has never left while the page is still unpainted:
    /// otherwise the cached picture disappears at `limit` before the live page ever paints.
    @Test(.timeLimit(.minutes(1)))
    func unmountedLoadingCoverDoesNotClearPictureBeforePaint() async throws {
        let (view, chromium, window) = try await pane()
        defer { view.page?.close(); window.close() }
        chromium.drawsInWindow = true
        // Simulate a view whose loadingView is not in the hierarchy while still unpainted (`leftFading == nil`).
        view.loadingView.removeFromSuperview()
        #expect(!view.model.hasPainted)
        #expect(view.loadingView.leftFading == nil)
        var cleared = false
        let mayClear = view.clearPictureWhenShown(limit: .milliseconds(80)) { cleared = true }
        try await Task.sleep(for: .milliseconds(220))
        #expect(!cleared, "clearPictureWhenShown cleared the cached picture before the page painted")
        #expect(!mayClear())
        // Once the live page paints and draws in place, the picture clears promptly.
        view.model.markPainted()
        try await waitUntil(.seconds(10)) { cleared }
        #expect(cleared, "the picture stayed after the live page painted in place")
        #expect(mayClear())
    }
}
