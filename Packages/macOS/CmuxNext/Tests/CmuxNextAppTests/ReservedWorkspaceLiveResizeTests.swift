import AppKit
import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextDesign
import CmuxNextSidebar
import CmuxNextTabs
import CmuxNextTestSupport
import Testing

/// Page-sync fix 2: the next Cmd-N's workspace view (`WindowController.reservedContent`), built ahead out of sight in
/// the window's content host (`addPrewarmedSubview`), keeps its size through a person's live resize of the window and
/// takes the final size once the resize ended.
///
/// It followed every step before. Its New Tab page draws out of sight at each new size (`PageWebView.drawsAway`), so a
/// window-edge drag at the user's speed on the other Mac showed that page to Chromium at the drag's first step, hid it
/// where the edge rested, and showed it again (ps-ps-chr-D-s1: 3 WasShown/WasHidden in the drag, and the hide evicted
/// another page's kept frame, a compositor teardown). Its layout ran in every step too (0.65 ms p50 of each).
@MainActor @Suite(.serialized, .closesItsWindows) struct ReservedWorkspaceLiveResizeTests {
    /// A window whose live resize the test sets (`NSWindow.inLiveResize` is true only while a person drags an edge).
    final class LiveResizeWindow: NSWindow {
        var isLive = false
        override var inLiveResize: Bool { isLive }
    }

    /// The stand-in for the reserved workspace's New Tab page: each size it takes out of sight is a frame Chromium
    /// draws. It drew before (`WorkspacePageRedrawing`), as the reserved page has by the time a person resizes.
    final class PageStandIn: NSView, WorkspacePageRedrawing {
        var hasDrawnFrame = true
        func whenRedrawn(_ body: @escaping () -> Void) {}
        private(set) var sizes: [NSSize] = []
        override func setFrameSize(_ newSize: NSSize) {
            if newSize != frame.size { sizes.append(newSize) }
            super.setFrameSize(newSize)
        }
        func forget() { sizes.removeAll() }
    }

    struct Rig {
        let window: LiveResizeWindow
        let host: NSView
        let reserved: WorkspaceContentView
        let page: PageStandIn

        /// A person starts dragging an edge: AppKit tells every view in the window (`viewWillStartLiveResize`).
        func startLiveResize() {
            window.isLive = true
            tellEveryView { $0.viewWillStartLiveResize() }
        }

        /// One step of a window-edge drag: the window takes `width` and lays out, as AppKit's resize loop does.
        func step(width: CGFloat) {
            window.setContentSize(NSSize(width: width, height: 860))
            window.contentView?.layoutSubtreeIfNeeded()
        }

        /// The live resize ends: AppKit tells every view in the window (`viewDidEndLiveResize`), then lays out.
        /// `stillLive`: the window still reports the resize after the end, as it can for the drag's last layout.
        func endLiveResize(stillLive: Bool = false) {
            window.isLive = stillLive
            tellEveryView { $0.viewDidEndLiveResize() }
            window.contentView?.layoutSubtreeIfNeeded()
        }

        private func tellEveryView(_ call: (NSView) -> Void) {
            func tell(_ view: NSView) {
                call(view)
                view.subviews.forEach(tell)
            }
            window.contentView.map(tell)
        }
    }

    func makeRig() -> Rig {
        let window = LiveResizeWindow(contentRect: NSRect(x: -4000, y: -4000, width: 1300, height: 860),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 1300, height: 860))
        window.contentView = host
        let page = PageStandIn(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        page.autoresizingMask = [.width, .height]
        let layout = NSView(frame: page.frame)
        layout.addSubview(page)
        let reserved = WorkspaceContentView(layoutView: layout, bar: TabStripView(model: TabStripModel()))
        // As `WindowController.reservedContent` mounts it.
        reserved.setParked(true)
        host.addPrewarmedSubview(reserved)
        host.layoutSubtreeIfNeeded()
        page.forget()
        return Rig(window: window, host: host, reserved: reserved, page: page)
    }

    /// A drag of the window's edge leaves the reserved workspace, and so its page, at the size it had; the end gives
    /// it the window's final size once, out of sight.
    @Test func theReservedWorkspaceKeepsItsSizeThroughALiveResizeAndTakesTheFinalOneAtItsEnd() throws {
        let rig = makeRig()
        defer { rig.window.close() }
        try #require(rig.reserved.frame.size == rig.host.bounds.size,
                     "SETUP: the reserved workspace is not at the window's size")
        let before = rig.reserved.frame.size

        rig.startLiveResize()
        for width in [1350.0, 1420, 1580, 1300, 1100, 1059] { rig.step(width: width) }
        #expect(rig.reserved.frame.size == before,
                "the reserved workspace followed the live resize out of sight: \(rig.reserved.frame.size)")
        #expect(rig.page.sizes.isEmpty,
                "the reserved page took \(rig.page.sizes.count) sizes in the drag, a frame drawn out of sight each")

        rig.endLiveResize()
        #expect(rig.reserved.frame.size == rig.host.bounds.size,
                "after the resize the reserved workspace is \(rig.reserved.frame.size), not the window's size")
        #expect(!rig.reserved.frame.intersects(rig.host.bounds),
                "the reserved workspace came into the window's content")
        #expect(rig.page.sizes.count == 1, "the end gave the reserved page \(rig.page.sizes.count) sizes, not one")

        rig.step(width: 1120)
        #expect(rig.reserved.frame.size == rig.host.bounds.size,
                "a resize after the end left the reserved workspace off the window's size")
    }

    /// The drag's last layout can come after the end while the window still reports the resize
    /// (`LayoutRootView.whenSettled`): it does not start a hold that no end follows.
    @Test func aLayoutAfterTheEndThatStillReportsTheResizeDoesNotHoldAgain() {
        let rig = makeRig()
        defer { rig.window.close() }
        rig.startLiveResize()
        for width in [1350.0, 1100] { rig.step(width: width) }
        rig.endLiveResize(stillLive: true)
        rig.step(width: 1060)
        #expect(rig.reserved.frame.size == rig.host.bounds.size,
                "the late layout held the reserved workspace at \(rig.reserved.frame.size), the window is 1060 wide")
        rig.window.isLive = false
    }

    /// Each live resize holds anew: one drag's end does not leave the next drag's steps to autoresizing.
    @Test func eachLiveResizeHoldsAnew() {
        let rig = makeRig()
        defer { rig.window.close() }
        rig.startLiveResize()
        rig.step(width: 1400)
        rig.endLiveResize()
        let before = rig.reserved.frame.size
        rig.page.forget()

        rig.startLiveResize()
        for width in [1500.0, 1200] { rig.step(width: width) }
        #expect(rig.reserved.frame.size == before,
                "the second drag moved the reserved workspace from \(before) to \(rig.reserved.frame.size)")
        #expect(rig.page.sizes.isEmpty, "the reserved page took \(rig.page.sizes.count) sizes in the second drag")
        rig.endLiveResize()
        #expect(rig.reserved.frame.size == rig.host.bounds.size, "the second end left the reserved workspace off size")
    }

    /// Held through a real live resize in the app's window root (its content host sized by constraints), then shown
    /// before the drag ends (a socket or agent command; keys wait for the mouse-up): `WindowRootView.show` shows it at
    /// once, at the window's size, with no wait for its page (the user, 2026-11-28: "Resizing windows or panes should
    /// never be blocked by waiting for something for any reason"), and the drag's end leaves it alone.
    @Test func aReservedViewHeldInTheWindowRootShowsAtOnceAtTheWindowsSize() throws {
        _ = NSApplication.shared
        let root = WindowRootView(sidebar: SidebarContainerView(model: SidebarModel()))
        let window = LiveResizeWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 640),
                                      styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered,
                                      defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = root
        WorkspaceSwitchRedrawHoldTests.settle(root)
        let old = WorkspaceSwitchRedrawHoldTests.workspace(NSView())
        WorkspaceSwitchRedrawHoldTests.show(old, in: root)
        let page = WorkspaceSwitchRedrawHoldTests.DrawnPage()
        let reserved = WorkspaceSwitchRedrawHoldTests.workspace(page)
        reserved.setParked(true) // as `WindowController.reservedContent` mounts it
        root.contentHost.addPrewarmedSubview(reserved)
        let parked = reserved.frame.size

        window.isLive = true
        Self.tellEveryView(in: window) { $0.viewWillStartLiveResize() }
        window.setContentSize(NSSize(width: 1240, height: 640))
        WorkspaceSwitchRedrawHoldTests.settle(root)
        try #require(root.contentHost.bounds.size != parked, "SETUP: the drag left the content host at \(parked)")
        try #require(reserved.frame.size == parked, "no hold in the window root: it followed to \(reserved.frame.size)")

        root.show(reserved)
        let host = root.contentHost.bounds.size
        #expect(reserved.alphaValue == 1, "the held reserved view waited for its page")
        #expect(page.asked == 0, "the show asked the held reserved view's page to redraw before it showed")
        #expect(old.isHidden, "the outgoing workspace stayed after the show")
        #expect(reserved.frame.size == host, "shown at \(reserved.frame.size), not the window's \(host)")

        window.isLive = false
        Self.tellEveryView(in: window) { $0.viewDidEndLiveResize() }
        WorkspaceSwitchRedrawHoldTests.settle(root)
        #expect(reserved.frame.size == root.contentHost.bounds.size, "the end moved the shown view")
    }

    static func tellEveryView(in window: NSWindow, _ call: (NSView) -> Void) {
        func tell(_ view: NSView) {
            call(view)
            view.subviews.forEach(tell)
        }
        window.contentView.map(tell)
    }

    /// The hold gives the view flexible margins only (``LiveResizeHoldingView/maskWhileHeld``) from the drag's start to
    /// its end: in a window whose layout engine sizes its views (every app window), the superview's layout pass also
    /// sets the view's frame from its autoresizing-mask constraints, which declining `resize(withOldSuperviewSize:)`
    /// does not stop (#72708 review). The end gives the mask back; a view shown in the drag keeps its shower's mask.
    @Test func theHoldKeepsOnlyFlexibleMarginsUntilTheEnd() {
        let rig = makeRig()
        defer { rig.window.close() }
        let mask = rig.reserved.autoresizingMask
        let held = LiveResizeHoldingView.maskWhileHeld
        rig.startLiveResize()
        #expect(rig.reserved.autoresizingMask == held, "held with mask \(rig.reserved.autoresizingMask.rawValue)")
        rig.step(width: 1500)
        #expect(rig.reserved.autoresizingMask == held)
        rig.endLiveResize()
        #expect(rig.reserved.autoresizingMask == mask, "the end left mask \(rig.reserved.autoresizingMask.rawValue)")

        rig.startLiveResize()
        rig.step(width: 1400)
        rig.reserved.setParked(false)
        rig.reserved.frame = rig.host.bounds
        rig.reserved.autoresizingMask = [.width]
        rig.step(width: 1380)
        rig.endLiveResize()
        #expect(rig.reserved.autoresizingMask == [.width], "the end replaced the shower's mask")
    }

    /// A mask set in the drag stays, empty included: the hold gives back only the mask it replaced itself. Shown, then
    /// withdrawn before the drag ends, a hidden workspace keeps `withdraw`'s empty mask, so it does not follow later
    /// resizes while hidden and its next show still waits for a redraw at the new size; shown into a card arrangement
    /// (`arrangeOnScreen` empties the mask, `arrangeContent` sizes it), it keeps that arrangement's (#72708 review).
    @Test func aMaskSetInTheDragStaysEvenWhenEmpty() throws {
        let rig = makeRig()
        defer { rig.window.close() }
        rig.startLiveResize()
        let held = LiveResizeHoldingView.maskWhileHeld
        try #require(rig.reserved.autoresizingMask == held, "SETUP: the first drag held nothing")
        rig.step(width: 1500)
        // `WindowRootView.show`, then `withdraw` before another step reaches it.
        rig.reserved.setParked(false)
        rig.reserved.frame = rig.host.bounds
        rig.reserved.autoresizingMask = [.width, .height]
        rig.reserved.isHidden = true
        rig.reserved.setParked(true)
        rig.reserved.autoresizingMask = []
        rig.endLiveResize()
        #expect(rig.reserved.autoresizingMask == [],
                "the end gave a withdrawn workspace mask \(rig.reserved.autoresizingMask.rawValue)")

        // Mounted as the reserved workspace again (unhiding a parked one unparks it), as `addPrewarmedSubview` does.
        rig.reserved.isHidden = false
        rig.reserved.setParked(true)
        rig.reserved.autoresizingMask = [.width, .height]
        rig.startLiveResize()
        try #require(rig.reserved.autoresizingMask == held, "SETUP: the second drag held nothing")
        rig.step(width: 1400)
        // `WindowRootView.show`, then `arrangeOnScreen`.
        rig.reserved.setParked(false)
        rig.reserved.frame = NSRect(x: 0, y: 0, width: 700, height: 860)
        rig.reserved.autoresizingMask = [.width, .height]
        rig.reserved.autoresizingMask = []
        rig.step(width: 1380)
        #expect(rig.reserved.autoresizingMask == [],
                "the next step gave an arranged workspace mask \(rig.reserved.autoresizingMask.rawValue)")
        rig.endLiveResize()
        #expect(rig.reserved.autoresizingMask == [],
                "the end gave an arranged workspace mask \(rig.reserved.autoresizingMask.rawValue)")
    }

    /// A live resize whose end never reaches the view: the next resize gives it the window's whole size, not its own
    /// change added to the held size. This rig's host has no layout engine, where AppKit calls
    /// `resize(withOldSuperviewSize:)` only on a subview with a mask: the hold's mask is never empty (#72708 review).
    @Test func aResizeAfterAHoldWithNoEndTakesTheWindowsWholeSize() {
        let rig = makeRig()
        defer { rig.window.close() }
        rig.startLiveResize()
        rig.step(width: 1500)
        rig.window.isLive = false
        rig.step(width: 1200)
        #expect(rig.reserved.frame.size == rig.host.bounds.size,
                "after a hold with no end the reserved workspace is \(rig.reserved.frame.size), not 1200 wide")
        rig.step(width: 1250)
        #expect(rig.reserved.frame.size == rig.host.bounds.size,
                "a later resize left the reserved workspace off the window's size")
    }

    /// A shown workspace follows every step: only the parked one out of sight keeps its size.
    @Test func aShownWorkspaceFollowsEveryStep() {
        let rig = makeRig()
        defer { rig.window.close() }
        rig.reserved.setParked(false)
        rig.reserved.frame = rig.host.bounds
        rig.reserved.autoresizingMask = [.width, .height]
        rig.startLiveResize()
        for width in [1350.0, 1100] {
            rig.step(width: width)
            #expect(rig.reserved.frame.size == rig.host.bounds.size, "the shown workspace did not follow to \(width)")
        }
        rig.endLiveResize()
    }

    /// Showing the reserved workspace during a resize ends its hold: it follows the next step as its autoresizing mask
    /// says, and the end leaves the frame its shower gave it (here half the window, as a card's `arrangeContent` can).
    @Test func showingTheReservedWorkspaceEndsItsHold() {
        let rig = makeRig()
        defer { rig.window.close() }
        rig.startLiveResize()
        rig.step(width: 1500)
        rig.reserved.setParked(false)
        rig.reserved.frame = NSRect(x: 0, y: 0, width: 750, height: 860)
        rig.reserved.autoresizingMask = [.width]
        rig.host.layoutSubtreeIfNeeded()
        rig.page.forget()

        rig.step(width: 1460)
        let shown = NSRect(x: 0, y: 0, width: 710, height: 860)
        #expect(rig.reserved.frame == shown,
                "the shown workspace is \(rig.reserved.frame) after the step, not \(shown)")
        #expect(!rig.page.sizes.isEmpty, "the shown workspace's page did not follow the drag's next step")
        rig.page.forget()

        rig.endLiveResize()
        #expect(rig.reserved.frame == shown, "the end moved the shown workspace to \(rig.reserved.frame)")
        #expect(rig.page.sizes.isEmpty, "the end resized a workspace shown in the drag: \(rig.page.sizes)")
    }
}
