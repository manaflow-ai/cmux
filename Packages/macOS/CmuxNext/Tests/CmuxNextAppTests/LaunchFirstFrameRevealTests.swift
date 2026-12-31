import AppKit
@testable import CmuxNextApp
import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Testing

/// Leo's first-frame call (BACKLOG "Ideas"): a cold launch with a saved layout paints it in its first
/// frame and goes live with no flash. Leo, 2026-11-27: "stop putting the opaque thing from the start
/// like it should just load fast look like as it was asap ... all as soon as it comes": the launch
/// window's pane draws its tab strip and content from its first frame, and `LaunchReveal` only tracks
/// when their data lands. Nothing is held clear or faded in, before the first frame or after it. A
/// real pane in a window.
@MainActor @Suite(.serialized, .closesItsWindows) struct LaunchFirstFrameRevealTests {
    final class LaunchWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled],
                              backing: .buffered, defer: false)
        let reveal = LaunchReveal(deadline: .seconds(60))
        let pane: PaneContentView

        init() {
            window.isReleasedWhenClosed = false
            pane = PaneContentView(stripModel: TabStripModel(tabs: [TabItem(id: TabID("a"), title: "A")]), reveal: reveal)
            pane.frame = window.contentLayoutRect
            window.contentView = pane
            window.orderFrontRegardless()
            pane.layoutSubtreeIfNeeded()
        }

        /// Whether `view` draws in the next frame as it will stay: fully opaque, with no fade running.
        func drawsAtOnce(_ view: NSView) -> Bool {
            view.alphaValue == 1 && view.layer?.animation(forKey: "opacity") == nil
        }

        func tearDown() {
            // A test that ends with its frame still up (one whose page never painted) would leave
            // `LaunchImageHold.shared` counting it for the rest of the process: the pane's deinit
            // does not end the hold by design, so the next test to await it would take the 4 s
            // backstop instead of returning at once.
            pane.clearLaunchImage()
            window.orderOut(nil)
            window.close()
        }
    }

    /// A stand-in for an agent page's last frame (`AgentPaneLaunchImages`).
    private static func lastFrame() -> NSImage {
        NSImage(size: NSSize(width: 40, height: 30), flipped: false) { rect in
            NSColor.textBackgroundColor.setFill()
            rect.fill()
            return true
        }
    }

    /// Leo 2026-10-22, on a chat at launch: it "flickers the initial thing/paints and renders it...
    /// and then it just goes to black screen for a while". The pane drew the chat's last frame, took
    /// it back at `paneLaunchImageLimit`, and showed its empty loading state until the page reported
    /// a first frame — which waits on acpmux reading the chat, several seconds on a busy daemon. The
    /// frame stays while the page it stands in for is still coming; the pane's own give-up on a page
    /// that never reports is what ends it then (`AgentPaneLoadingView`).
    @Test func theLastFrameWaitsForThePageItStandsInFor() async throws {
        let launch = LaunchWindow()
        defer { launch.tearDown() }
        launch.pane.showLaunchImage(Self.lastFrame(), limit: .milliseconds(40))
        launch.pane.launchImageMayClear = { false }
        try await Task.sleep(for: .milliseconds(300))
        #expect(launch.pane.launchImageView != nil,
                "the pane took back the chat's last frame while its page was still coming, leaving it empty")
    }

    /// A frame held over a page that has drawn is the other half: its limit still takes it, so a
    /// cover that outlived its purpose never stays (`coverMove`).
    @Test func theLastFrameGoesAtItsLimitOnceThePageDrew() async throws {
        let launch = LaunchWindow()
        defer { launch.tearDown() }
        launch.pane.showLaunchImage(Self.lastFrame(), limit: .milliseconds(40))
        launch.pane.launchImageMayClear = { true }
        try await Task.sleep(for: .milliseconds(300))
        #expect(launch.pane.launchImageView == nil, "a frame over a page that had drawn stayed past its limit")
    }

    /// Leo, after a relaunch (paraphrased): the loading after restarting is really bad. The chat's page showed before
    /// the window drew it in place and drew its empty document, white over the whole pane, above the chat's last frame
    /// below it (5 frames of a relaunch, 2026-11-30, cmux#68720's frames). The frame comes up over the page as it shows
    /// (`AgentPaneView.whenPageShowsOverPicture`) and stays until it goes; it takes no clicks there.
    @Test func theLastFrameComesUpOverThePageAsItShowsAndTakesNoClicks() throws {
        let launch = LaunchWindow()
        defer { launch.tearDown() }
        launch.pane.showLaunchImage(Self.lastFrame())
        let image = try #require(launch.pane.launchImageView)
        let host = launch.pane.contentHost
        let page = NSView(frame: host.bounds)
        host.addSubview(page)
        #expect(host.subviews.last === page)
        launch.pane.raiseLaunchImage(ifShowing: image)
        #expect(host.subviews.last === image, "the chat's last frame stayed under a page that showed before it drew")
        let middle = host.convert(NSPoint(x: host.bounds.midX, y: host.bounds.midY), to: host.superview)
        #expect(host.hitTest(middle) === page, "the chat's last frame over the page took its clicks")
        launch.pane.clearLaunchImage(ifShowing: image)
        #expect(image.superview == nil)
    }

    @Test func aPreviousPageCannotClearTheNextPagesFrame() throws {
        let launch = LaunchWindow()
        defer { launch.tearDown() }
        launch.pane.showLaunchImage(Self.lastFrame())
        let previous = try #require(launch.pane.launchImageView)
        launch.pane.showLaunchImage(Self.lastFrame())
        let current = try #require(launch.pane.launchImageView)
        launch.pane.clearLaunchImage(ifShowing: previous)
        #expect(launch.pane.launchImageView === current,
                "the previous tab's delayed reveal took back the next tab's frame")
        launch.pane.clearLaunchImage(ifShowing: current)
        #expect(launch.pane.launchImageView == nil)
    }

    @Test func resizingThePaneDropsTheOldSizeFrame() {
        let launch = LaunchWindow()
        defer { launch.tearDown() }
        launch.pane.showLaunchImage(Self.lastFrame())
        #expect(launch.pane.launchImageView != nil)
        launch.pane.setFrameSize(NSSize(width: 700, height: 600))
        launch.pane.layoutSubtreeIfNeeded()
        #expect(launch.pane.launchImageView == nil,
                "a launch snapshot from the old pane width remained visible after resize")
    }

    /// A chat whose header tools join the pane's tab row once its page reports them
    /// (`pane.tabRowTools`), as a restored chat's page does on its first render.
    final class RowChat: NSView, PaneTabRowSharing {
        var reported: CGFloat = 0 {
            didSet { onTabRowToolsChange?() }
        }
        var onTabRowToolsChange: (() -> Void)?
        var tabRowToolsWidth: CGFloat? { reported > 0 ? reported : nil }
        var tabRowToolsNeed: CGFloat? { reported > 0 ? reported : nil }
        func setTabRow(height: CGFloat, trailingInset: CGFloat) {}
    }

    /// Leo 2026-10-24: "on the first load after a restart, I saw a black screen for the Chromium, the
    /// Agent pane area". The saved frame of a chat is the chat's own view at quit, which shares the
    /// tab row and so fills the whole pane. At launch the page has not reported its row tools yet, so
    /// the pane lays its content under the strip; once the page draws its header and reports them,
    /// the content grows back over the row to exactly the frame's size. That resize took the frame
    /// and showed the empty loading state (black in dark mode) until the chat was read, 0.5-1.6 s on
    /// the fleet's restore bench. A frame the pane grows to fit stays.
    @Test func aChatJoiningTheTabRowKeepsItsLastFrame() throws {
        let launch = LaunchWindow()
        defer { launch.tearDown() }
        let chat = RowChat()
        launch.pane.show(chat)
        launch.pane.layoutSubtreeIfNeeded()
        let underStrip = launch.pane.contentHost.bounds.size
        let full = launch.pane.bounds.size
        try #require(underStrip.height < full.height, "the test pane has no tab strip to share")
        var clearedCallbacks = 0
        // The saved frame came back a point short of the pane on the fleet (816x680 against 816x681).
        let frame = NSImage(size: NSSize(width: full.width, height: full.height - 1), flipped: false) { rect in
            NSColor.textBackgroundColor.setFill()
            rect.fill()
            return true
        }
        launch.pane.showLaunchImage(frame)
        launch.pane.onLaunchImageCleared = { clearedCallbacks += 1 }
        let shown = try #require(launch.pane.launchImageView)
        chat.reported = 120
        launch.pane.needsLayout = true
        launch.pane.layoutSubtreeIfNeeded()
        #expect(launch.pane.contentHost.bounds.size == full, "the chat's tools did not take the tab row")
        #expect(launch.pane.launchImageView === shown,
                "the pane dropped the chat's last frame when the chat joined the tab row, showing its empty loading state")
        #expect(clearedCallbacks == 0)
        // Any other size still drops it: those pixels are from another layout.
        launch.pane.setFrameSize(NSSize(width: 700, height: 600))
        launch.pane.layoutSubtreeIfNeeded()
        #expect(launch.pane.launchImageView == nil)
    }

    @Test(arguments: [false, true])
    func aPageThatLeavesThePaneTakesItsUnpaintedFrameWithIt(parks: Bool) {
        let launch = LaunchWindow()
        defer { launch.tearDown() }
        launch.pane.show(NSView())
        launch.pane.showLaunchImage(Self.lastFrame())
        launch.pane.launchImageMayClear = { false }
        launch.pane.detachContent(parks: parks)
        #expect(launch.pane.launchImageView == nil,
                "a closed or displaced page left its last frame covering the empty pane")
        #expect(launch.pane.launchImageMayClear == nil)
    }

    @Test func tabsThatArriveBeforeTheFirstFrameDrawInIt() {
        let launch = LaunchWindow()
        defer { launch.tearDown() }
        // The saved tabs, before the window ever drew (PaneController's first strip sync).
        launch.reveal.markReady(.tabs)
        #expect(launch.drawsAtOnce(launch.pane.stripView), "the first frame drew the saved tabs clear, then faded them in")
        #expect(!launch.reveal.isReady(.pane), "the pane's region waits for its own data")
        #expect(launch.drawsAtOnce(launch.pane.contentHost), "the pane's content was held clear until its data landed")
    }

    @Test func contentThatArrivesBeforeTheFirstFrameDrawsInIt() {
        let launch = LaunchWindow()
        defer { launch.tearDown() }
        // An agent page's last image, shown as the window opens (PaneController.showSelected).
        launch.reveal.markReady(.pane)
        #expect(launch.drawsAtOnce(launch.pane.contentHost), "the first frame drew the pane clear, then faded it in")
    }

    /// startup-every-path (Mac cold-launch video, 2026-11-25): the sidebar painted about 1.5 s before the main pane.
    /// A chat tab whose view waits for the first frame or the daemon's tree draws its saved page (`drawLastPage`)
    /// with `.pane` still not ready, so the held content kept that picture clear until the reveal deadline. The
    /// picture is the pane's content from the last quit: it draws in the first frame, as a terminal's saved frame does.
    @Test func aChatsLastFrameDrawsInTheFirstFrame() {
        let launch = LaunchWindow()
        defer { launch.tearDown() }
        launch.pane.showLaunchImage(Self.lastFrame())
        #expect(!launch.reveal.isReady(.pane), "the region itself waits for the live page")
        #expect(launch.drawsAtOnce(launch.pane.contentHost), "the chat's saved page stayed clear until the reveal deadline")
    }

    /// A host with no screen commits no frame (the layer gets no presentation copy).
    @Test(.enabled("a window with no screen draws no frame") { await MainActor.run { !NSScreen.screens.isEmpty } },
          .enabled("animation speed is off on this host") { await MainActor.run { Motion.speed != .off } })
    func nothingIsHeldClearInTheFirstFrame() throws {
        let launch = LaunchWindow()
        defer { launch.tearDown() }
        // The window's first frame, before any region is ready: everything draws in it.
        CATransaction.flush()
        try #require(launch.pane.stripView.layer?.presentation() != nil, "the window drew no frame")
        #expect(launch.drawsAtOnce(launch.pane.stripView), "the first frame drew the tab strip clear")
        #expect(launch.drawsAtOnce(launch.pane.contentHost), "the first frame drew the pane clear")
        launch.reveal.markReady(.tabs)
        #expect(launch.drawsAtOnce(launch.pane.stripView), "tabs that came after the first frame faded in from clear")
    }

    @Test func aPaintedChatRebindClearsItsDeferredLaunchImage() throws {
        let launch = LaunchWindow()
        defer { launch.tearDown() }
        let pane = launch.pane
        pane.showLaunchImage(Self.lastFrame())
        let image = try #require(pane.launchImageView)
        pane.holdDeferredLaunchImage(ifShowing: image)
        pane.clearDeferredLaunchImage()
        #expect(pane.launchImageView == nil)
        #expect(pane.launchImageMayClear == nil)
        #expect(image.superview == nil)
        #expect(pane.deferredLaunchImage == nil)
    }

    @Test func aPaintedChatRebindKeepsItsParkingCoverUntilTheMoveFrame() throws {
        let launch = LaunchWindow()
        defer { launch.tearDown() }
        let pane = launch.pane
        pane.showLaunchImage(Self.lastFrame())
        let cover = try #require(pane.launchImageView)
        var reveals = 0
        pane.onLaunchImageCleared = { reveals += 1 }
        pane.clearDeferredLaunchImage()
        #expect(pane.launchImageView === cover)
        #expect(reveals == 0)
        pane.clearLaunchImage(ifShowing: cover)
        #expect(reveals == 1)
    }

    /// Leo, 2026-12-15: "the cached view of things is there... then it disappears!!!"
    /// A deferred or restoring agent pane installs its launch image before its live view exists.
    /// `holdDeferredLaunchImage` must keep that cached image visible past `paneLaunchImageLimit`,
    /// hand off cleanly via `attachLaunchImageClearGuard` once the view attaches, and still clear
    /// at its bounded fallback if no view ever attaches.
    @Test func aDeferredLaunchImageStaysPastPostPaintLimitUntilViewAttachesOrFallbackExpires() async throws {
        let launch = LaunchWindow()
        defer { launch.tearDown() }
        launch.pane.showLaunchImage(Self.lastFrame(), limit: .milliseconds(40))
        let image = try #require(launch.pane.launchImageView)
        launch.pane.holdDeferredLaunchImage(ifShowing: image, limit: .milliseconds(250))
        // Past the 40 ms post-paint limit while still deferred: the cached image must stay.
        try await Task.sleep(for: .milliseconds(100))
        #expect(launch.pane.launchImageView === image,
                "a deferred pane dropped its cached launch image before its live view attached")
        // Once the live view attaches with a guard returning false, the deferred fallback is replaced.
        launch.pane.attachLaunchImageClearGuard(ifShowing: image, limit: .milliseconds(40)) { false }
        launch.pane.clearDeferredLaunchImage() // A rebind must respect the live view's new guard.
        try await Task.sleep(for: .milliseconds(220))
        #expect(launch.pane.launchImageView === image,
                "an attached unpainted view lost its cached launch image")
        // Bounded fallback: a deferred image whose view never attaches still clears at its own limit.
        launch.pane.holdDeferredLaunchImage(ifShowing: image, limit: .milliseconds(60))
        try await Task.sleep(for: .milliseconds(160))
        #expect(launch.pane.launchImageView == nil,
                "a deferred launch image with no view ever attaching outlived its bounded fallback")
    }

    /// A sub-rect launch image captured under a native row (`at: place, paneSize: pane.bounds.size`)
    /// must survive the pane growing to `paneSize` when the chat joins the tab row.
    @Test func aSubRectLaunchImageWithPaneSizeSurvivesJoiningTheTabRow() throws {
        let launch = LaunchWindow()
        defer { launch.tearDown() }
        let chat = RowChat()
        launch.pane.show(chat)
        launch.pane.layoutSubtreeIfNeeded()
        let fullPaneSize = launch.pane.bounds.size
        let subRectImage = NSImage(size: NSSize(width: fullPaneSize.width, height: fullPaneSize.height - 60), flipped: false) { rect in
            NSColor.textBackgroundColor.setFill()
            rect.fill()
            return true
        }
        let place = CGRect(x: 0, y: 60, width: subRectImage.size.width, height: subRectImage.size.height)
        launch.pane.showLaunchImage(subRectImage, at: place, paneSize: fullPaneSize)
        #expect(launch.pane.launchImageView != nil)
        chat.reported = 80
        launch.pane.needsLayout = true
        launch.pane.layoutSubtreeIfNeeded()
        #expect(launch.pane.launchImageView != nil,
                "a sub-rect launch image with paneSize vanished when the chat joined the tab row")
    }
}
