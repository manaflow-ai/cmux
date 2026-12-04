import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
@testable import CmuxNextPages
import CmuxNextPagesTestSupport
import CmuxNextTestSupport
import Foundation
import Testing

/// A cold New Tab page in Chromium under a pane's paint hold (a Cmd-T with no prewarmed page). The hold keeps the tab
/// before it on screen until the page draws its first frame, and its alpha hid the page's Chromium window: a hidden
/// Chromium page draws no frame, so the page never reported one and every cold Cmd-T showed the new tab only at the
/// hold's limit, 500 ms (540 to 600 ms after the key in the running app, and the strip's cell with it). The page now
/// draws that first frame out of sight, outside the window, and the frame ends the hold: the page comes back in place
/// and shows in the transaction that ends it.
///
/// The page is a real agent page view on the shared page host with a fake Chromium (the package's tests have no
/// Chromium host); the hold is the pane's own (`PanePaintHold`).
@MainActor @Suite(.serialized, .closesItsWindows)
struct PanePaintHoldUnpaintedChromiumTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    @Test func aPageThatNeverPaintedDrawsItsFirstFrameOutOfSightAndThatFrameEndsTheHold() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "unpainted-hold-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "index.html")
        try Data("<html><body></body></html>".utf8).write(to: file)
        let view = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent)),
                                              source: .bundled(file), pageHost: true, testRoot: true, chromium: FakeChromiumHosting()))
        defer { view.close() }
        await view.page?.chromiumStart?.value
        try #require(view.pageDrawsOverCovers, "setup: the page does not show in Chromium")

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = try #require(window.contentView, "setup: no content view")
        let outgoing = NSView(frame: host.bounds)
        host.addSubview(outgoing)
        view.frame = host.bounds
        host.addSubview(view)
        view.layoutSubtreeIfNeeded()
        try #require(!view.model.hasPainted && view.awaitsFirstPaint, "setup: the page painted before the hold")

        let hold = PanePaintHold(owner: "test.unpainted-chromium")
        var released = false
        hold.begin(outgoing: outgoing, incoming: view, in: host, release: { _ in released = true })
        view.layoutSubtreeIfNeeded()
        try #require(hold.kept === outgoing, "setup: the hold keeps no tab before the page")
        // The fault: in place under the hold's clear view, the page was hidden to Chromium and drew nothing.
        #expect(view.holdsPageAway, "the page that never painted stays in place under the hold, where Chromium draws nothing")
        #expect(view.page?.chromiumShows == true, "the page that never painted is hidden to Chromium for the hold: it draws no first frame, and the hold runs to its limit")

        view.model.markPainted()
        #expect(hold.kept == nil && released, "the page's first frame did not end the hold: it keeps the tab before it until its limit")
        #expect(!view.holdsPageAway, "the hold ended and the page stayed outside the window: the pane shows neither tab")
        #expect(view.isOpaqueUpToItsWindow, "the hold ended and the page stayed clear")
        view.layoutSubtreeIfNeeded()
        #expect(view.page?.chromiumShows == true, "the page is hidden to Chromium after the hold showed it")
    }

    /// A cold New Tab page whose pane draws the last New Tab page's picture under it: the pane holds nothing, so the tab's
    /// cell and the picture show in the switch's frame (no tab before it kept until the page's first frame).
    @Test func aNewTabPageOverItsPictureShowsAtOnceAndOneWithoutKeepsTheHold() throws {
        let view = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent)), source: .bundled(URL(fileURLWithPath: "/dev/null")), pageHost: true, testRoot: true))
        defer { view.close() }
        let outgoing = NSView()
        try #require(!view.model.hasPainted && view.awaitsFirstPaint, "setup: the page painted")
        #expect(PanePaintHold.holds(view, replacing: outgoing), "a New Tab page with no picture shows a clear pane at once")
        view.drawsLastPage = { true }
        #expect(!PanePaintHold.holds(view, replacing: outgoing), "a New Tab page over its picture keeps the tab before it until its first frame: its cell and picture wait")
        view.model.markPainted()
        #expect(!view.standsInAtOnce, "a page that painted stands in for nothing")
    }
}
