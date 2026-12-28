#if DEBUG
import CmuxNextDesignTestSupport
import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
@testable import CmuxNextPages
import CmuxNextPagesTestSupport
import CmuxNextTabs
import CmuxNextTestSupport
import Foundation
import Testing

/// A Cloud start draws the machine's chat out of sight first (`paintParked`) while its pane is built outside the
/// window. `PaneContentView.show` defers installation via `WindowEntryHandoff`, so `refreshChromiumVisibility()` runs
/// while the chat is still parked and reports hidden. When the pane enters the window and installs the chat in the
/// same window at the same size, `PaneContentView.viewDidMoveToWindow()` must refresh Chromium visibility so the chat
/// shows immediately instead of staying blank until a workspace switch.
@MainActor @Suite(.serialized, .closesItsWindows, .inTreePagesOff)
struct DrawnAwayChatEntersItsPaneTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    @Test func aChatDrawnAwayShowsToChromiumWhenItsPaneEntersTheWindow() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appending(path: "drawn-away-chat-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "index.html")
        try Data("<html><body></body></html>".utf8).write(to: file)
        let hosting = FakeChromiumHosting()
        let chat = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost()), source: .bundled(file),
                                              pageHost: true, testRoot: true, chromium: hosting))
        let page = try #require(chat.page)
        defer { page.close() }
        await page.chromiumStart?.value
        let chromium = try #require(hosting.made.first, "setup: the chat made no Chromium page")
        chat.loadingView.leave(over: chat.pageContent, fades: false)

        let window = NSWindow(contentRect: CGRect(x: 200, y: 200, width: 800, height: 600), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = NSView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        window.contentView = content
        let pane = PaneContentView(stripModel: TabStripModel())
        pane.frame = content.bounds
        pane.layoutSubtreeIfNeeded()
        let size = pane.contentHost.bounds.size
        try #require(size.width > 0 && size.height > 0, "setup: the pane has no content size")

        let parking = PageOffscreenParking(frame: PageOffscreenParking.frame(in: content.bounds, size: size))
        (parking.identifier, parking.autoresizingMask) = (AgentPaneView.paintParkingID, [])
        content.addSubview(parking)
        chat.frame = parking.bounds
        parking.addSubview(chat)
        chat.layoutSubtreeIfNeeded()
        page.awayDrawing.drawnSize = page.bounds.size
        page.notePainted()
        chat.model.markPainted()
        page.setChromiumVisibility(true)
        try #require(chromium.visibility.last == false, "setup: a chat that drew out of sight reports hidden")

        pane.show(chat)
        pane.refreshChromiumVisibility()
        try #require(chat.superview === parking, "setup: the pane's show did not wait for its window")
        try #require(chromium.visibility.last == false)

        content.addSubview(pane)
        #expect(chat.superview === pane.contentHost, "the pane did not take the chat when it entered the window")
        #expect(chromium.visibility.last == true, "the chat taken into its pane stayed hidden to Chromium")
    }
}
#endif
