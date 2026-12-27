import CmuxNextDesignTestSupport
import AppKit
@testable import CmuxNextApp
import CmuxNextDaemon
@testable import CmuxNextDesign
import CmuxNextTestSupport
import Testing

/// Empty cmux window over a full screen transition (user, 2026-11-25): a background cmux window drew over another
/// window's full screen enter and exit, about 0.6 s each. It was parked in ANOTHER app's full screen Space (Chrome's, on
/// the same display), where it had followed a child panel declared `.fullScreenAuxiliary`: AppKit keeps a child on its
/// parent's Space, and the child may join a full screen Space. A main window's child panels that cmux makes and marks
/// (`FullScreenFollowingChild`) now carry that behavior only while the window itself is in full screen; every other
/// child (a Chromium page window, a panel cmux did not mark) keeps its own.
///
/// Real ShellWindows, their real `addChildWindow` override and the real overlay host panel. A window's full screen
/// transition is AppKit's will/did enter and exit notifications, which a test posts to a private center for its own
/// window with the app's transition tracker on that center (`LiveResizeWindows`, as `LiveResizePerWindowTests`); a
/// failed one is a call to the window's real delegate (`WindowController`), as AppKit makes it, since AppKit posts
/// nothing for it. A window's close is a real `close()`, whose willClose AppKit posts to the app's center, with a
/// tracker on that center as the app's is.
@MainActor @Suite(.serialized, .closesItsWindows) struct FullScreenChildSpacesTests {
    /// `body` runs with the app's transition tracker on a private center.
    private func tracked(_ body: (NotificationCenter) throws -> Void) rethrows {
        let center = NotificationCenter()
        let app = LiveResizeWindows.shared
        LiveResizeWindows.shared = LiveResizeWindows(center: center)
        defer { LiveResizeWindows.shared = app }
        try body(center)
    }

    /// `body` runs with a transition tracker on the app's own center, as the app's is, so it hears what AppKit itself
    /// posts there (a window's willClose when it closes). The test posts nothing to that center.
    private func trackedOnTheAppsCenter(_ body: () throws -> Void) rethrows {
        let app = LiveResizeWindows.shared
        LiveResizeWindows.shared = LiveResizeWindows()
        defer { LiveResizeWindows.shared = app }
        try body()
    }

    /// A main window with its real controller, which is the window's delegate, as the app makes them
    /// (`FullScreenTransitionTests`). The services stay alive with the controller.
    private func mainWindowController() throws -> (WindowController, AppServices) {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let record = try JSONDecoder().decode(WindowRecord.self, from: Data(#"{"id":"full-screen-child-spaces","workspace_key":"fscs1"}"#.utf8))
        let controller = WindowController(state: WindowState(record: record), services: services, frame: NSRect(x: 200, y: 200, width: 1100, height: 720))
        return (controller, services)
    }

    private func shellWindow() -> ShellWindow {
        _ = NSApplication.shared
        let window = ShellWindow(contentRect: CGRect(x: -3000, y: -3000, width: 800, height: 500), styleMask: [.titled, .resizable],
                                 backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSView(frame: CGRect(x: 0, y: 0, width: 800, height: 500))
        window.orderFrontRegardless()
        return window
    }

    /// The window's overlay host panel, showing a toast (as a toast or a page's overlay shows in normal use).
    private func showToast(on window: NSWindow) -> WindowOverlayHost {
        let host = WindowOverlayHost.host(for: window)
        _ = host.present(NSView(frame: CGRect(x: 0, y: 0, width: 40, height: 20)),
                         options: OverlayOptions(kind: .toast, anchor: CGRect(x: 10, y: 10, width: 10, height: 10), passesThroughClicks: true))
        return host
    }

    /// A child panel cmux makes and marks (a native popup, as the omnibar's), with `behavior`.
    private func panel(_ behavior: NSWindow.CollectionBehavior) -> NSPanel {
        let panel = NativePopupPanel(identifier: "test.fullScreenChild")
        panel.setFrame(CGRect(x: -3000, y: -3000, width: 100, height: 60), display: false)
        panel.collectionBehavior = behavior
        return panel
    }

    /// A panel cmux did not mark (Chromium's own bubbles and popups can be panels), with `behavior`.
    private func unmarkedPanel(_ behavior: NSWindow.CollectionBehavior) -> NSPanel {
        let panel = NSPanel(contentRect: CGRect(x: -3000, y: -3000, width: 100, height: 60), styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = behavior
        return panel
    }

    private func auxiliary(_ child: NSWindow) -> Bool { child.collectionBehavior.contains(.fullScreenAuxiliary) }

    private func post(_ name: Notification.Name, _ window: NSWindow, on center: NotificationCenter) {
        center.post(name: name, object: window)
    }

    /// The overlay host panel of a window that is not in full screen cannot join a full screen Space, so it cannot take
    /// its window into one. Its other behaviors stay.
    @Test(.inTreePagesOff) func aChildPanelOfAWindowedWindowCannotJoinAFullScreenSpace() {
        tracked { _ in
            let window = shellWindow()
            let host = showToast(on: window)
            #expect(host.panel.parent === window)
            #expect(!auxiliary(host.panel), "a windowed cmux window's overlay panel may join another app's full screen Space")
            #expect(host.panel.collectionBehavior.isSuperset(of: [.transient, .ignoresCycle]))
            window.close()
        }
    }

    /// Two main windows of one app, both with their overlay panel attached: while A enters and sits in full screen, B
    /// (windowed, behind it) keeps a panel that cannot join A's full screen Space; A's own panel goes with A, and
    /// leaves it with A.
    @Test(.inTreePagesOff) func aSecondWindowsPanelStaysOutOfTheFirstWindowsFullScreen() {
        tracked { center in
            let a = shellWindow(), b = shellWindow()
            let hostA = showToast(on: a), hostB = showToast(on: b)
            #expect(hostA.panel.parent === a && hostB.panel.parent === b)
            post(NSWindow.willEnterFullScreenNotification, a, on: center)
            #expect(auxiliary(hostA.panel), "A's panel must go with A into its full screen Space")
            #expect(!auxiliary(hostB.panel), "B's panel could join A's full screen Space and take B with it")
            post(NSWindow.didEnterFullScreenNotification, a, on: center)
            #expect(auxiliary(hostA.panel) && !auxiliary(hostB.panel))
            post(NSWindow.willExitFullScreenNotification, a, on: center)
            #expect(auxiliary(hostA.panel), "A's panel stays with A while it leaves")
            post(NSWindow.didExitFullScreenNotification, a, on: center)
            #expect(!auxiliary(hostA.panel) && !auxiliary(hostB.panel))
            b.close()
            a.close()
        }
    }

    /// Auxiliary from willEnter (before AppKit moves the window to its new Space) until didExit, entering and leaving
    /// twice. A failed enter or exit is the window's delegate (`aFailedTransitionEndsThroughTheWindowsOwnDelegate`).
    @Test func aChildPanelFollowsItsWindowAcrossTheTransitions() {
        tracked { center in
            let window = shellWindow()
            let child = panel([.fullScreenAuxiliary, .transient, .ignoresCycle])
            window.addChildWindow(child, ordered: .above)
            #expect(!auxiliary(child))

            for _ in 0..<2 {
                post(NSWindow.willEnterFullScreenNotification, window, on: center)
                #expect(auxiliary(child), "the child must be auxiliary before AppKit moves its window into the new full screen Space")
                post(NSWindow.didEnterFullScreenNotification, window, on: center)
                post(NSWindow.willExitFullScreenNotification, window, on: center)
                #expect(auxiliary(child), "the child stays with its window while it leaves")
                post(NSWindow.didExitFullScreenNotification, window, on: center)
                #expect(!auxiliary(child))
            }
            #expect(child.collectionBehavior.isSuperset(of: [.transient, .ignoresCycle]))
            child.close()
            window.close()
        }
    }

    /// AppKit posts nothing for a transition it gives up on; it calls the window's delegate, the real `WindowController`
    /// here. After a failed enter the window is windowed, so its panels cannot join a full screen Space; after a failed
    /// exit it is still in full screen, so its panels stay with it. AppKit puts `.fullScreen` in the style mask when an
    /// enter starts, so the mask cannot tell the two apart: each delegate method says which one failed.
    @Test func aFailedTransitionEndsThroughTheWindowsOwnDelegate() throws {
        try tracked { center in
            let (controller, services) = try mainWindowController()
            let window = try #require(controller.window)
            let delegate: any NSWindowDelegate = controller
            let child = panel([.fullScreenAuxiliary, .transient])
            window.addChildWindow(child, ordered: .above)
            #expect(!auxiliary(child))

            post(NSWindow.willEnterFullScreenNotification, window, on: center)
            #expect(auxiliary(child))
            delegate.windowDidFailToEnterFullScreen?(window)
            #expect(!auxiliary(child), "after a failed enter a windowed window's panel can join a full screen Space")
            #expect(!Motion.isFullScreenTransitioning(window))

            post(NSWindow.willEnterFullScreenNotification, window, on: center)
            post(NSWindow.didEnterFullScreenNotification, window, on: center)
            post(NSWindow.willExitFullScreenNotification, window, on: center)
            delegate.windowDidFailToExitFullScreen?(window)
            #expect(auxiliary(child), "after a failed exit the full screen window's panel cannot stay in its Space")
            #expect(!Motion.isFullScreenTransitioning(window))
            #expect(child.collectionBehavior.contains(.transient))

            child.close()
            controller.teardown()
            window.close()
            _ = services
        }
    }

    /// A marked panel taken off its window (the window's real `removeChildWindow`) has its own behavior again: a panel
    /// cmux shows on its own, as the palette with no window under it, can show over a full screen Space as before. The
    /// next window it comes under decides again. A marked panel that never declared the behavior never gets it.
    @Test func aChildPanelTakenOffItsWindowHasItsOwnBehaviorAgain() {
        tracked { center in
            let a = shellWindow(), b = shellWindow()
            let child = panel([.fullScreenAuxiliary, .transient])
            a.addChildWindow(child, ordered: .above)
            #expect(!auxiliary(child))
            a.removeChildWindow(child)
            #expect(child.parent == nil)
            #expect(auxiliary(child), "a panel off its windowed window kept that window's rule")
            #expect(child.collectionBehavior.contains(.transient))

            post(NSWindow.willEnterFullScreenNotification, b, on: center)
            b.addChildWindow(child, ordered: .above)
            #expect(auxiliary(child))
            b.removeChildWindow(child)
            a.addChildWindow(child, ordered: .above)
            #expect(child.parent === a)
            #expect(!auxiliary(child), "a panel moved from a full screen window to a windowed one kept the behavior")

            let plain = panel([.transient])
            b.addChildWindow(plain, ordered: .above)
            #expect(!auxiliary(plain), "a panel that never declared the behavior got it in full screen")
            b.removeChildWindow(plain)
            #expect(!auxiliary(plain), "a panel that never declared the behavior got it off its window")
            post(NSWindow.didEnterFullScreenNotification, b, on: center)
            post(NSWindow.willExitFullScreenNotification, b, on: center)
            post(NSWindow.didExitFullScreenNotification, b, on: center)
            for window in [child, plain] { window.close() }
            a.close()
            b.close()
        }
    }

    /// The panels of a window that closes (a real `close()`; AppKit posts its willClose) have their own behavior again,
    /// so a panel that outlives its window is not left with that window's rule.
    @Test func aClosingWindowsPanelsHaveTheirOwnBehaviorAgain() {
        trackedOnTheAppsCenter {
            let window = shellWindow()
            let child = panel([.fullScreenAuxiliary, .transient])
            window.addChildWindow(child, ordered: .above)
            #expect(!auxiliary(child))
            window.close()
            #expect(auxiliary(child), "the panel of a closed window kept that window's rule")
            #expect(child.collectionBehavior.contains(.transient))
            child.close()
        }
    }

    /// A child added while the window enters full screen is auxiliary at once; one that never declared the behavior (a
    /// Chromium page's input window) never gets it.
    @Test func aChildAddedWhileEnteringJoinsAndAnUndeclaredChildIsLeftAlone() {
        tracked { center in
            let window = shellWindow()
            let first = panel([.fullScreenAuxiliary, .transient])
            window.addChildWindow(first, ordered: .above)
            post(NSWindow.willEnterFullScreenNotification, window, on: center)
            let late = panel([.fullScreenAuxiliary, .transient])
            let page = NSWindow(contentRect: CGRect(x: -3000, y: -3000, width: 100, height: 60), styleMask: [.borderless], backing: .buffered, defer: false)
            page.isReleasedWhenClosed = false
            window.addChildWindow(late, ordered: .above)
            window.addChildWindow(page, ordered: .above)
            #expect(auxiliary(first) && auxiliary(late))
            #expect(!auxiliary(page))
            post(NSWindow.didEnterFullScreenNotification, window, on: center)
            post(NSWindow.willExitFullScreenNotification, window, on: center)
            post(NSWindow.didExitFullScreenNotification, window, on: center)
            #expect(!auxiliary(first) && !auxiliary(late))
            #expect(!auxiliary(page))
            for child in [first, late, page] { child.close() }
            window.close()
        }
    }

    /// Only the child panels cmux marks follow their window. A Chromium page window keeps the full screen behavior
    /// Chromium gave it (Mission Control keeps a page's full screen and Spaces behaviors too, cmux#48535), and so does a
    /// panel cmux did not mark, windowed or in full screen.
    @Test func childrenCmuxDidNotMarkKeepTheirOwnBehavior() {
        tracked { center in
            let window = shellWindow()
            let page = NSWindow(contentRect: CGRect(x: -3000, y: -3000, width: 100, height: 60), styleMask: [.borderless], backing: .buffered, defer: false)
            page.isReleasedWhenClosed = false
            page.collectionBehavior = [.managed, .fullScreenAuxiliary]
            let foreign = unmarkedPanel([.fullScreenAuxiliary, .transient])
            window.addChildWindow(page, ordered: .above)
            window.addChildWindow(foreign, ordered: .above)
            #expect(auxiliary(page), "a windowed window's page window lost the behavior Chromium gave it")
            #expect(auxiliary(foreign) && foreign.collectionBehavior.contains(.transient), "a windowed window's unmarked panel lost its own behavior")
            // Each one's behavior as AppKit holds it once added, not the literal set: without the rule (1b4284f5) the
            // page read back other than `[.managed, .fullScreenAuxiliary]`, `.managed` being AppKit's default.
            let given = (page: page.collectionBehavior, foreign: foreign.collectionBehavior)
            post(NSWindow.willEnterFullScreenNotification, window, on: center)
            post(NSWindow.didEnterFullScreenNotification, window, on: center)
            #expect(page.collectionBehavior == given.page && foreign.collectionBehavior == given.foreign)
            post(NSWindow.willExitFullScreenNotification, window, on: center)
            post(NSWindow.didExitFullScreenNotification, window, on: center)
            #expect(page.collectionBehavior == given.page && foreign.collectionBehavior == given.foreign)
            for child in [page, foreign] { child.close() }
            window.close()
        }
    }
}
