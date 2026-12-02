import AppKit
@testable import CmuxNextApp
import CmuxNextDesign
import CmuxNextTabs
import CmuxNextTestSupport
import Testing

/// Page-sync fix 2: the next Cmd-N's workspace view (`WindowController.reservedContent`), built ahead out of sight in the
/// window's content host (`addPrewarmedSubview`), keeps its size through a person's live resize of the window and takes
/// the final size once the resize ended.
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

    /// The stand-in for the reserved workspace's New Tab page: each size it takes out of sight is a frame Chromium draws.
    final class PageStandIn: NSView {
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

        /// One step of a window-edge drag: the window takes `width` and lays out, as AppKit's resize loop does.
        func step(width: CGFloat) {
            window.setContentSize(NSSize(width: width, height: 860))
            window.contentView?.layoutSubtreeIfNeeded()
        }

        /// The live resize ends: AppKit tells every view in the window (`viewDidEndLiveResize`), then lays out.
        func endLiveResize() {
            window.isLive = false
            func tell(_ view: NSView) {
                view.viewDidEndLiveResize()
                view.subviews.forEach(tell)
            }
            window.contentView.map(tell)
            window.contentView?.layoutSubtreeIfNeeded()
        }
    }

    func makeRig() -> Rig {
        let window = LiveResizeWindow(contentRect: NSRect(x: -4000, y: -4000, width: 1300, height: 860), styleMask: [.borderless],
                                      backing: .buffered, defer: false)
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

    /// A drag of the window's edge leaves the reserved workspace, and so its page, at the size it had; the end gives it
    /// the window's final size once, out of sight.
    @Test func theReservedWorkspaceKeepsItsSizeThroughALiveResizeAndTakesTheFinalOneAtItsEnd() throws {
        let rig = makeRig()
        defer { rig.window.close() }
        try #require(rig.reserved.frame.size == rig.host.bounds.size, "SETUP: the reserved workspace is not at the window's size")
        let before = rig.reserved.frame.size

        rig.window.isLive = true
        for width in [1350.0, 1420, 1580, 1300, 1100, 1059] { rig.step(width: width) }
        #expect(rig.reserved.frame.size == before,
                "the reserved workspace followed the window's live resize out of sight: \(before) became \(rig.reserved.frame.size)")
        #expect(rig.page.sizes.isEmpty,
                "the reserved workspace's page took \(rig.page.sizes.count) sizes in the drag, a frame Chromium draws out of sight for each")

        rig.endLiveResize()
        #expect(rig.reserved.frame.size == rig.host.bounds.size,
                "the reserved workspace is not at the window's size after the resize: \(rig.reserved.frame.size), window \(rig.host.bounds.size)")
        #expect(!rig.reserved.frame.intersects(rig.host.bounds), "the reserved workspace came into the window's content")
        #expect(rig.page.sizes.count == 1, "the end gave the reserved page \(rig.page.sizes.count) sizes, not one: \(rig.page.sizes)")

        // The drag's last layout can come after its end (`LayoutRootView.whenSettled`): it adds only its own change.
        rig.step(width: 1120)
        #expect(rig.reserved.frame.size == rig.host.bounds.size,
                "a resize after the end left the reserved workspace off the window's size")
    }

    /// A live resize whose end never reaches the view: the next resize gives it the window's whole size, not its own
    /// change added to the held size.
    @Test func aResizeAfterAHoldWithNoEndTakesTheWindowsWholeSize() {
        let rig = makeRig()
        defer { rig.window.close() }
        rig.window.isLive = true
        rig.step(width: 1500)
        rig.window.isLive = false
        rig.step(width: 1200)
        #expect(rig.reserved.frame.size == rig.host.bounds.size,
                "after a hold with no end the reserved workspace is \(rig.reserved.frame.size), the window \(rig.host.bounds.size)")
        rig.step(width: 1250)
        #expect(rig.reserved.frame.size == rig.host.bounds.size, "a later resize left the reserved workspace off the window's size")
    }

    /// A shown workspace follows every step: only the parked one out of sight keeps its size.
    @Test func aShownWorkspaceFollowsEveryStep() {
        let rig = makeRig()
        defer { rig.window.close() }
        rig.reserved.setParked(false)
        rig.reserved.frame = rig.host.bounds
        rig.reserved.autoresizingMask = [.width, .height]
        rig.window.isLive = true
        for width in [1350.0, 1100] {
            rig.step(width: width)
            #expect(rig.reserved.frame.size == rig.host.bounds.size, "the shown workspace did not follow the window to \(width)")
        }
        rig.endLiveResize()
    }

    /// Showing the reserved workspace during a resize (`WindowRootView.show` sizes it) ends its hold: the end does not
    /// resize it again.
    @Test func showingTheReservedWorkspaceEndsItsHold() {
        let rig = makeRig()
        defer { rig.window.close() }
        rig.window.isLive = true
        rig.step(width: 1500)
        rig.reserved.setParked(false)
        rig.reserved.frame = rig.host.bounds
        rig.reserved.autoresizingMask = [.width, .height]
        rig.host.layoutSubtreeIfNeeded()
        rig.page.forget()

        rig.step(width: 1460)
        #expect(rig.reserved.frame == rig.host.bounds, "the shown workspace did not follow the drag's next step")
        #expect(!rig.page.sizes.isEmpty, "the shown workspace's page did not follow the drag's next step")
        rig.page.forget()

        rig.endLiveResize()
        #expect(rig.reserved.frame == rig.host.bounds)
        #expect(rig.page.sizes.isEmpty, "the end resized a workspace shown in the drag: \(rig.page.sizes)")
    }
}
