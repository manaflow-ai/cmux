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

    /// On a transparent (wallpaper/glass) Chromium pane, clearing `launchImageView` must happen BEFORE
    /// `pageContent` moves back on screen when `markPainted()` fires — never leaving the old transparent
    /// snapshot and the live transparent Chromium page composited together.
    @Test func seeThroughChromiumClearsLaunchImageBeforeMovingPageOnScreen() async throws {
        let (view, _, window, host) = try await makeChat(painted: false)
        defer { view.page?.close(); window.close() }
        let scope = ThemeScope(level: .workspace)
        scope.root(host)
        scope.setSurfaceBackgrounds(SurfaceBackgrounds(overrides: [.agentPane: SurfaceBackground(opacity: 0.5)]))
        try #require(AgentPaneLaunchImagePolicy.isSeeThrough(view), "setup: pane should be see-through with 0.5 opacity surface background")

        var events: [String] = []
        var sawPageAwayWhenCleared = false
        view.standOverPicture()
        view.holdChromiumPageUntilPainted(beforeReveal: { [weak view] in
            events.append("clearLaunchImage")
            sawPageAwayWhenCleared = view?.holdsPageAway == true && view?.pageContent.frame.intersects(view?.bounds ?? .zero) == false
            view?.pictureBelowWent()
        })
        view.layoutSubtreeIfNeeded()
        #expect(view.holdsPageAway)
        #expect(!view.pageContent.frame.intersects(view.bounds))

        view.model.markPainted()
        #expect(events == ["clearLaunchImage"], "launch image must clear synchronously on paint for see-through panes")
        #expect(sawPageAwayWhenCleared, "launch image must clear while Chromium page is still held off-screen")
        #expect(!view.holdsPageAway, "Chromium page must return on-screen after clearing the launch image")
        #expect(view.pageContent.frame.intersects(view.bounds))
    }

    /// Even when `holdsPageAway` was already armed (e.g. spare adoption waking a hibernated chat),
    /// `holdChromiumPageUntilPainted(beforeReveal:)` must still clear the transparent launch picture
    /// before the held page returns on screen.
    @Test func seeThroughAlreadyHeldChromiumStillClearsBeforeReveal() async throws {
        let (view, _, window, host) = try await makeChat(painted: false)
        defer { view.page?.close(); window.close() }
        let scope = ThemeScope(level: .workspace)
        scope.root(host)
        scope.setSurfaceBackgrounds(SurfaceBackgrounds(overrides: [.agentPane: SurfaceBackground(opacity: 0.5)]))
        try #require(AgentPaneLaunchImagePolicy.isSeeThrough(view))

        view.holdPageAway(moved: { [weak view] in view?.page?.chromiumWindowMoved() })
        #expect(view.holdsPageAway)

        var clearedWhileAway = false
        view.standOverPicture()
        view.holdChromiumPageUntilPainted(beforeReveal: { [weak view] in
            clearedWhileAway = view?.holdsPageAway == true
        })
        view.model.markPainted()
        #expect(clearedWhileAway, "already-held Chromium page did not clear launch image before revealing")
        #expect(!view.holdsPageAway)
    }

    /// On a see-through pane, `clearPictureWhenShown` must clear immediately once revealed (not wait
    /// for 2 in-place frames / up to 3 s while both transparent text layers composite together).
    @Test func seeThroughClearPictureWhenShownDoesNotWaitForExtraInPlaceFrames() async throws {
        let (view, chromium, window, host) = try await makeChat(painted: false)
        defer { view.page?.close(); window.close() }
        let scope = ThemeScope(level: .workspace)
        scope.root(host)
        scope.setSurfaceBackgrounds(SurfaceBackgrounds(overrides: [.agentPane: SurfaceBackground(opacity: 0.5)]))
        try #require(AgentPaneLaunchImagePolicy.isSeeThrough(view))
        chromium.drawsInWindow = false

        var cleared = false
        let mayClear = view.clearPictureWhenShown(limit: .seconds(30)) { cleared = true }
        #expect(!cleared)
        view.model.markPainted()
        #expect(cleared, "see-through pane waited for in-place frames while live transparent page was visible")
        #expect(mayClear())
    }

    /// A chat that went hidden in `AgentPageDrawnParking` preserves its pre-hide cover picture for
    /// `AgentPaneHibernationCapture.frame()`, avoiding a redundant or row-released blank snapshot.
    @Test(.timeLimit(.minutes(1)))
    func hibernationCaptureReusesDrawnParkingHiddenCover() async throws {
        #expect(AgentPageDrawnParking.limit >= 6)
        #expect(AgentPageDrawnParking.coverLimit >= 16)
        #expect(AgentPageDrawnParking.keepFor >= .seconds(60))

        var chats: [(AgentPaneView, FakeChromiumPage, NSWindow, NSView)] = []
        for _ in 0...AgentPageDrawnParking.limit { chats.append(try await makeChat(painted: true)) }
        let (oldest, _, window, host) = chats[0]
        defer { for chat in chats { chat.0.page?.close(); chat.2.close() } }
        for chat in chats.dropFirst() {
            chat.0.removeFromSuperview()
            chat.0.frame = host.bounds
            host.addSubview(chat.0)
        }

        let ctx = try #require(CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let cg = try #require(ctx.makeImage())
        let picture = NSImage(cgImage: cg, size: Self.size)

        #expect(AgentPageDrawnParking.park(oldest))
        let keeper = try #require(AgentPageDrawnParking.of(window))
        keeper.snapshotOverride = { _ in picture }
        for chat in chats.dropFirst() { #expect(AgentPageDrawnParking.park(chat.0)) }
        for _ in 0..<100 where !oldest.isHidden { await Task.yield() }
        try #require(oldest.isHidden)

        #expect(AgentPageDrawnParking.hiddenCover(of: oldest) === picture)
        let captured = await AgentPaneHibernationCapture(view: oldest).frame()
        #expect(captured != nil, "hibernation capture should reuse drawn-parking pre-hide cover")
        #expect(captured?.size == Self.size)
    }
}
#endif
