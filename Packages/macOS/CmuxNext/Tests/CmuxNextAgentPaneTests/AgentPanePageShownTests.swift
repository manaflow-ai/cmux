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
        view.holdsPageAway = true
        var cleared = false
        view.whenPageDrawsInPlace(limit: .seconds(30)) { cleared = true }
        try await waitUntil(.milliseconds(400)) { cleared }
        #expect(!cleared, "frames of a page held away cleared the picture")
        view.holdsPageAway = false
        try await waitUntil(.seconds(10)) { cleared }
        #expect(cleared)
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
}
