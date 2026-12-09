#if DEBUG
import AppKit
import CmuxNextDesign
@testable import CmuxNextPages
import CmuxNextPagesTestSupport
import CmuxNextTestSupport
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// A see-through Chromium chat page (`page.setSeeThrough(true)`) must never draw on screen while a saved picture
/// (`launchImageView`) stands behind it: otherwise the old saved transcript and the live transcript overlap.
@MainActor @Suite(.serialized, .closesItsWindows)
struct ChromiumCoverOverlapTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private final class FakeCoverHost: NSView, AgentPaneMoveCoverHost {
        var launchImageView: NSView?
        var launchImageInvokesResizeCallback = false
        var onLaunchImageCleared: (() -> Void)?
        var clearedCount = 0

        func showLaunchImage(_ image: NSImage, at _: CGRect?, limit: Duration) {
            let view = NSView(frame: bounds)
            addSubview(view, positioned: .below, relativeTo: nil)
            launchImageView = view
        }

        func clearLaunchImage(ifShowing image: NSView) {
            guard launchImageView === image else { return }
            launchImageView?.removeFromSuperview()
            launchImageView = nil
            clearedCount += 1
            let cleared = onLaunchImageCleared
            onLaunchImageCleared = nil
            cleared?()
        }
    }

    private static let size = NSSize(width: 800, height: 600)

    private func makeChat(painted: Bool) async throws -> (AgentPaneView, FakeChromiumPage, NSWindow, NSView) {
        _ = NSApplication.shared
        let file = try #require(AgentPageTestRoot.page)
        let hosting = FakeChromiumHosting()
        let view = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost(), sessionId: "chat-overlap"),
                                              source: .bundled(file), pageHost: true, testRoot: true, chromium: hosting))
        let page = try #require(view.page)
        await page.chromiumStart?.value
        let chromium = try #require(hosting.made.last)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.size), styleMask: .titled,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSView(frame: NSRect(origin: .zero, size: Self.size))
        window.contentView = host
        view.frame = host.bounds
        host.addSubview(view)
        view.layoutSubtreeIfNeeded()
        try #require(view.debugShowsChromium, "the page shows in Chromium")
        if painted {
            view.loadingView.leave(over: view.pageContent, fades: false)
            view.model.markPainted()
        }
        return (view, chromium, window, host)
    }

    /// A normal relaunched Chromium chat (not only a New Tab or rebuilt page) stays outside the window over its
    /// saved launch picture until it paints, so it never composites live text on top of the old picture.
    @Test func aRelaunchedChromiumChatLiesOutsideTheWindowUntilItPaints() async throws {
        let (view, _, window, _) = try await makeChat(painted: false)
        defer { view.page?.close(); window.close() }
        let place = view.pageContent.frame
        #expect(!view.model.hasPainted)
        view.standOverPicture()
        view.holdChromiumPageUntilPainted()
        view.layoutSubtreeIfNeeded()
        #expect(view.holdsPageAway, "a relaunched Chromium chat was not held away over its launch picture")
        #expect(!view.pageContent.frame.intersects(view.bounds),
                "the Chromium page overlapped its launch picture before painting: \(view.pageContent.frame)")
        #expect(!view.debugPageOnScreen)
        view.model.markPainted()
        view.layoutSubtreeIfNeeded()
        #expect(view.pageContent.frame == place, "the chat did not return in place once painted")
        #expect(!view.holdsPageAway)
    }

    /// A Chromium chat returning from hidden drawn-parking with a saved picture stays outside the window even when
    /// the pane size did not change, then returns in place and clears the picture once Chromium draws a fresh frame.
    @Test(.timeLimit(.minutes(1)))
    func aHiddenParkedChromiumChatWithAPictureStaysAwayUntilItsFreshFrame() async throws {
        var chats: [(AgentPaneView, FakeChromiumPage, NSWindow, NSView)] = []
        for _ in 0...AgentPageDrawnParking.limit { chats.append(try await makeChat(painted: true)) }
        let (oldest, _, window, host) = chats[0]
        defer { for chat in chats { chat.0.page?.close(); chat.2.close() } }
        for chat in chats.dropFirst() {
            chat.0.removeFromSuperview()
            chat.0.frame = host.bounds
            host.addSubview(chat.0)
        }

        let picture = NSImage(size: Self.size)
        #expect(AgentPageDrawnParking.park(oldest))
        let keeper = try #require(AgentPageDrawnParking.of(window))
        keeper.snapshotOverride = { _ in picture }
        for chat in chats.dropFirst() { #expect(AgentPageDrawnParking.park(chat.0)) }
        for _ in 0..<100 where !oldest.isHidden { await Task.yield() }
        try #require(oldest.isHidden, "setup: oldest chat did not go hidden with a cover picture")

        let cover = FakeCoverHost(frame: host.bounds)
        host.addSubview(cover)
        let installed = AgentPageDrawnParking.install(oldest, in: cover, at: cover.bounds, fills: true, cover: cover)
        #expect(installed)
        #expect(cover.launchImageView != nil, "setup: saved picture was not installed")
        #expect(oldest.holdsPageAway, "Chromium chat stayed in place over its saved picture on unhide")
        #expect(!oldest.pageContent.frame.intersects(oldest.bounds),
                "Chromium chat overlapped its saved picture before drawing a fresh frame: \(oldest.pageContent.frame)")

        // Trigger layout so `placeChromiumMove` starts `waitForChromiumMove` and asks Chromium for a fresh frame.
        oldest.layoutSubtreeIfNeeded()
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while (oldest.holdsPageAway || cover.launchImageView != nil), clock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!oldest.holdsPageAway, "Chromium chat remained held away after its fresh frame landed")
        #expect(cover.launchImageView == nil && cover.clearedCount == 1,
                "saved picture was not cleared when the fresh Chromium frame landed")
        #expect(oldest.pageContent.frame.intersects(oldest.bounds),
                "Chromium chat did not return in place after clearing its saved picture")
    }
}
#endif
