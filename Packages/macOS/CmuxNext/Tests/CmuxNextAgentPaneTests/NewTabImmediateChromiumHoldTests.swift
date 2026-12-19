import AppKit
import CmuxNextPagesTestSupport
import CmuxNextTestSupport
import Testing
@testable import CmuxNextAgentPane
@testable import CmuxNextPages

/// When a New Tab page navigates immediately without `PanePaintHold`, an unpainted Chromium
/// page stays offscreen (`holdsPageAway`) while its view lays out at the pane's size and snaps
/// into place on `bootPaint` so its child window never flashes over glass.
@Suite(.serialized, .closesItsWindows)
@MainActor
struct NewTabImmediateChromiumHoldTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    @Test func unpaintedChromiumNewTabLayoutsOffscreenWhileHeldAwayAndRevealsOnBootPaint() async throws {
        _ = NSApplication.shared
        let file = try #require(AgentPageTestRoot.page)
        let hosting = FakeChromiumHosting()
        let model = AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent))
        let view = try #require(AgentPaneView(model: model, source: .bundled(file),
                                              pageHost: true, testRoot: true, chromium: hosting))
        defer { view.page?.close() }
        let page = try #require(view.page)
        await page.chromiumStart?.value
        let chromium = try #require(hosting.made.first)

        // Hold away before installation (zero bounds), then attach to a sized window and lay out.
        view.holdChromiumPageUntilPainted(rebuilt: false)
        #expect(view.holdsPageAway)
        #expect(page.drawsWhileAway)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        window.contentView = view
        window.orderFrontRegardless()
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()

        #expect(view.holdsPageAway, "Chromium must stay offscreen until boot paint")
        #expect(page.frame.size == view.topBar.pageFrame(in: view.bounds).size, "held page must resize to pane bounds")
        #expect(page.frame.origin != view.topBar.pageFrame(in: view.bounds).origin, "held page must remain outside window")
        #expect(chromium.visibility.last == true, "offscreen Chromium New Tab must remain visible to paint boot")

        // Boot paint snaps Chromium into place immediately.
        _ = await model.respond(to: AgentPaneRequest(body: ["method": "pane.painted", "params": ["newTabDrawn": true, "boot": true]]))
        #expect(!view.holdsPageAway)
        #expect(!page.drawsWhileAway)
        #expect(page.frame == view.topBar.pageFrame(in: view.bounds))
    }
}
