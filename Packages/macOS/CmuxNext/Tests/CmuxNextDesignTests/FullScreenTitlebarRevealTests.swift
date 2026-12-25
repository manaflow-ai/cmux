import AppKit
@testable import CmuxNextDesign
import CmuxNextTestSupport
import QuartzCore
import Testing

/// A full screen window's top row under the menu bar (the user's recording: with the pointer on the screen's top edge,
/// an empty grey bar with the three window buttons replaced the sidebar button, back, forward, + and the tab strip for
/// as long as the menu bar showed).
///
/// AppKit slides its titlebar strip down under the menu bar, over the window's content. While it is out the content
/// view sits under the menu bar, the strip shows only its buttons and the row leaves room for them; when it leaves,
/// when the window leaves full screen and when it is not a window this changes, everything is as it was. A test window
/// is never in full screen and AppKit's strip is a private class, so the strip here is a stand-in with the same shape
/// (a window, a container AppKit would slide, three buttons), read through the follower's seams; every number is in
/// points.
@MainActor @Suite(.closesItsWindows) struct FullScreenTitlebarRevealTests {
    /// A window 800 x 600 at (100, 100) and a strip 32 pt tall under a menu bar that covers `menuBar` points of the
    /// window: the container fills the strip's window, with three 14 pt buttons 9 pt in and 20 pt apart, centered, as
    /// macOS tiles them. The container's `y` in its window is the slide: 0 is out, 32 is away: wholly above its window,
    /// which shows nothing outside itself. No view above the container clips it, so only the window's frame says so.
    @MainActor final class Rig {
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 800, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: true)
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let stripWindow: NSWindow
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 32))
        let buttons: [NSView] = (0..<3).map { NSView(frame: NSRect(x: 9 + 20 * CGFloat($0), y: 9, width: 14, height: 14)) }
        let owner: TrafficLightsOwner
        let reveal: FullScreenTitlebarReveal
        var changes = 0
        var isOneThisChanges = true
        var hasStrip = true
        var stripIsShown = true

        init(menuBar: CGFloat = 30) {
            window.contentView = content
            stripWindow = NSWindow(contentRect: NSRect(x: 100, y: 700 - menuBar - 32, width: 800, height: 32), styleMask: [.borderless],
                                   backing: .buffered, defer: true)
            stripWindow.isOpaque = true
            stripWindow.hasShadow = true
            stripWindow.backgroundColor = .windowBackgroundColor
            let host = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 32))
            stripWindow.contentView = host
            stripWindow.contentView?.superview?.wantsLayer = true // the strip window's top view: its layer takes the mask
            let titlebar = NSView(frame: container.bounds)
            host.addSubview(container)
            container.addSubview(titlebar)
            for button in buttons { titlebar.addSubview(button) }
            owner = TrafficLightsOwner.of(window)
            reveal = owner.fullScreenTitlebar
            reveal.isOn = true
            reveal.applies = { [weak self] _ in self?.isOneThisChanges ?? false }
            reveal.strip = { [weak self] _ in
                guard let self, hasStrip else { return nil }
                return FullScreenTitlebarReveal.Strip(window: stripWindow, container: container, buttons: buttons, isShown: stripIsShown)
            }
        }

        /// The strip window's top view, whose layer takes the mask.
        var top: NSView? { stripWindow.contentView?.superview }
        /// How far the content view's top edge is below the window's top edge.
        var contentDrop: CGFloat { window.frame.height - content.convert(content.bounds, to: nil).maxY }
        var isMasked: Bool { top?.layer?.mask != nil }
        /// The strip's window is as the rig made it: opaque, with its shadow and its background.
        var stripIsAsMade: Bool { stripWindow.isOpaque && stripWindow.hasShadow && stripWindow.backgroundColor == NSColor.windowBackgroundColor }
        /// The strip's window lets the row show through: not opaque, no shadow, a clear background.
        var stripIsSeeThrough: Bool { !stripWindow.isOpaque && !stripWindow.hasShadow && stripWindow.backgroundColor == NSColor.clear }

        func follow() { reveal.follow(window, hearing: owner) { [weak self] in self?.changes += 1 } }
        /// AppKit's slide: the container `y` points up its window, heard through the owner as AppKit's own step is.
        func slide(to y: CGFloat) { container.setFrameOrigin(NSPoint(x: 0, y: y)) }
        func close() {
            window.closeAfterTest()
            stripWindow.closeAfterTest()
        }
    }

    // MARK: The geometry

    @Test func aStripUnderTheMenuBarDropsTheContentByWhatTheMenuBarCovers() {
        let buttons = [109, 129, 149].map { CGRect(x: $0, y: 647, width: 14, height: 14) }
        let strip = CGRect(x: 100, y: 638, width: 800, height: 32)
        let plan = FullScreenTitlebarReveal.plan(window: CGRect(x: 100, y: 100, width: 800, height: 600), strip: strip, shows: strip, buttons: buttons)
        #expect(plan == FullScreenTitlebarReveal.Plan(drop: 30, lightsMinX: 9, lightsSize: CGSize(width: 54, height: 14), holes: buttons))
    }

    /// A display whose menu bar has its own band above the window: the strip starts at the window's top, so nothing
    /// is covered above it. A strip still sliding in from above the window's top drops nothing either.
    @Test func aStripAtOrAboveTheWindowsTopDropsNothing() {
        let window = CGRect(x: 0, y: 0, width: 1512, height: 944)
        let button = CGRect(x: 9, y: 921, width: 14, height: 14)
        let atTop = CGRect(x: 0, y: 912, width: 1512, height: 32)
        #expect(FullScreenTitlebarReveal.plan(window: window, strip: atTop, shows: atTop, buttons: [button])?.drop == 0)
        let above = CGRect(x: 0, y: 930, width: 1512, height: 32)
        let showing = CGRect(x: 0, y: 930, width: 1512, height: 14)
        #expect(FullScreenTitlebarReveal.plan(window: window, strip: above, shows: showing, buttons: [button])?.drop == 0)
    }

    @Test func aStripThatIsAwayOrNotAMenuBarStripAsksNothing() {
        let window = CGRect(x: 100, y: 100, width: 800, height: 600)
        let strip = CGRect(x: 100, y: 638, width: 800, height: 32)
        let button = CGRect(x: 109, y: 647, width: 14, height: 14)
        // Away: clipped off (nothing shows), or all of it above the window.
        #expect(FullScreenTitlebarReveal.plan(window: window, strip: strip, shows: .zero, buttons: [button]) == nil)
        let over = CGRect(x: 100, y: 700, width: 800, height: 32)
        #expect(FullScreenTitlebarReveal.plan(window: window, strip: over, shows: over, buttons: [button]) == nil)
        // No button, a button larger than a titlebar, a button outside the window's width.
        #expect(FullScreenTitlebarReveal.plan(window: window, strip: strip, shows: strip, buttons: []) == nil)
        let large = CGRect(x: 109, y: 640, width: 40, height: 14)
        #expect(FullScreenTitlebarReveal.plan(window: window, strip: strip, shows: strip, buttons: [large]) == nil)
        let outside = CGRect(x: 90, y: 647, width: 14, height: 14)
        #expect(FullScreenTitlebarReveal.plan(window: window, strip: strip, shows: strip, buttons: [outside]) == nil)
        // Further down than any menu bar covers: 64 pt is the most, 65 is not a menu bar strip.
        let most = CGRect(x: 100, y: 604, width: 800, height: 32)
        #expect(FullScreenTitlebarReveal.plan(window: window, strip: most, shows: most, buttons: [button])?.drop == 64)
        let deeper = CGRect(x: 100, y: 603, width: 800, height: 32)
        #expect(FullScreenTitlebarReveal.plan(window: window, strip: deeper, shows: deeper, buttons: [button]) == nil)
    }

    /// The room is on the line a full screen window's top row already keeps, 16 pt under the content's top, wherever
    /// that top is: the row moves sideways only.
    @Test func theButtonsRoomIsOnTheRowsLineUnderTheContentsTop() {
        let size = CGSize(width: 54, height: 14)
        #expect(FullScreenTitlebarReveal.lights(minX: 9, size: size, contentTop: 600) == CGRect(x: 9, y: 577, width: 54, height: 14))
        #expect(FullScreenTitlebarReveal.lights(minX: 9, size: size, contentTop: 570).midY == 554)
    }

    // MARK: A strip that is out

    @Test func whileTheStripIsOutTheRowIsUnderTheMenuBarAndOnlyTheButtonsShow() throws {
        let rig = Rig()
        defer { rig.close() }
        _ = try #require(rig.top?.layer)
        let size = rig.content.frame.size
        rig.follow()
        #expect(rig.contentDrop == 30)
        #expect(rig.content.frame.size == size)
        #expect(rig.reveal.holes == [9, 29, 49].map { CGRect(x: $0, y: 9, width: 14, height: 14) })
        #expect(rig.isMasked)
        #expect(rig.stripIsSeeThrough)
        // The room for the buttons, in the window's coordinates: 9 pt in, centered 16 pt under the content's top (570).
        #expect(rig.reveal.room(in: rig.window) == CGRect(x: 9, y: 547, width: 54, height: 14))
        #expect(rig.changes == 1)
    }

    /// AppKit slides the container one step at a time: the content follows each step, and the row is told once when
    /// the strip comes out and once when it is away.
    @Test func theContentFollowsEachStepOfTheSlideAndGoesBackWhenTheStripIsAway() throws {
        let rig = Rig()
        defer { rig.close() }
        _ = try #require(rig.top?.layer)
        rig.slide(to: 32)
        rig.follow()
        #expect(rig.contentDrop == 0)
        #expect(rig.reveal.holes.isEmpty)
        #expect(rig.changes == 0)
        for (y, drop) in [(20, 10), (10, 20), (0, 30)] as [(CGFloat, CGFloat)] {
            rig.slide(to: y)
            #expect(rig.contentDrop == drop)
            #expect(rig.reveal.holes.count == 3)
            #expect(rig.changes == 1)
        }
        rig.slide(to: 32)
        #expect(rig.contentDrop == 0)
        #expect(rig.reveal.holes.isEmpty)
        #expect(!rig.isMasked)
        #expect(rig.stripIsAsMade)
        #expect(rig.reveal.room(in: rig.window) == nil)
        #expect(rig.changes == 2)
    }

    /// A strip whose window does not show (ordered out, or clear) is away wherever its container is.
    @Test func aStripWhoseWindowDoesNotShowIsAway() {
        let rig = Rig()
        defer { rig.close() }
        rig.stripIsShown = false
        rig.follow()
        #expect(rig.contentDrop == 0)
        #expect(!rig.isMasked)
        #expect(rig.reveal.room(in: rig.window) == nil)
        #expect(rig.changes == 0)
    }

    // MARK: Put back

    /// Leaving full screen and closing the window both stop the follower: everything is as it was at once, with no
    /// callback, and a later move of the strip changes nothing.
    @Test func stoppingPutsTheContentAndTheStripBack() throws {
        let rig = Rig()
        defer { rig.close() }
        _ = try #require(rig.top?.layer)
        rig.follow()
        #expect(rig.contentDrop == 30)
        rig.reveal.end(rig.window)
        #expect(rig.contentDrop == 0)
        #expect(rig.content.frame.origin == .zero)
        #expect(!rig.isMasked)
        #expect(rig.stripIsAsMade)
        #expect(rig.reveal.room(in: rig.window) == nil)
        #expect(rig.changes == 1)
        rig.slide(to: 10)
        #expect(rig.contentDrop == 0)
        #expect(!rig.isMasked)
        #expect(rig.changes == 1)
    }

    /// A content view something else placed while it was down (AppKit laying its frame view out) is left where that put
    /// it until the strip is away: it is never placed twice against another placer. The strip stays see-through.
    @Test func aContentViewPlacedBySomethingElseIsLeftUntilTheStripIsAway() throws {
        let rig = Rig()
        defer { rig.close() }
        _ = try #require(rig.top?.layer)
        rig.follow()
        #expect(rig.contentDrop == 30)
        rig.content.setFrameOrigin(.zero)
        rig.slide(to: 1)
        #expect(rig.contentDrop == 0)
        #expect(rig.reveal.holes.count == 3)
        rig.slide(to: 32)
        #expect(rig.contentDrop == 0)
        rig.slide(to: 0)
        #expect(rig.contentDrop == 30)
    }

    // MARK: Nothing changes

    @Test func aWindowThisDoesNotChangeStaysAsItIs() {
        let rig = Rig()
        defer { rig.close() }
        rig.isOneThisChanges = false
        rig.follow()
        rig.slide(to: 10)
        #expect(rig.contentDrop == 0)
        #expect(!rig.isMasked)
        #expect(rig.stripIsAsMade)
        #expect(rig.reveal.room(in: rig.window) == nil)
        #expect(rig.changes == 0)
    }

    @Test func withTheSwitchOffNothingIsFollowed() {
        let rig = Rig()
        defer { rig.close() }
        rig.reveal.isOn = false
        rig.follow()
        rig.slide(to: 10)
        #expect(rig.contentDrop == 0)
        #expect(!rig.isMasked)
        #expect(rig.stripIsAsMade)
        #expect(rig.reveal.room(in: rig.window) == nil)
        #expect(rig.changes == 0)
    }

    @Test func withNoStripFoundNothingChanges() {
        let rig = Rig()
        defer { rig.close() }
        rig.hasStrip = false
        rig.follow()
        #expect(rig.contentDrop == 0)
        #expect(!rig.isMasked)
        #expect(rig.stripIsAsMade)
        #expect(rig.reveal.room(in: rig.window) == nil)
        #expect(rig.changes == 0)
    }

    /// A window that is not in full screen, through the calls the window's delegate makes: no follower is made for
    /// it, its lights' frame is what it was, its content view does not move, and AppKit's strip is not found (its
    /// close button is in the window itself).
    @Test func aWindowThatIsNotInFullScreenIsNotFollowed() {
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 800, height: 600),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: true)
        defer { window.closeAfterTest() }
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        window.contentView = content
        let origin = content.frame.origin
        let lights = WindowTitlebar.trafficLightsFrame(in: window)
        var changes = 0
        FullScreenTitlebarReveal.follow(window) { changes += 1 }
        let madeNoOwner = TrafficLightsOwner.existing(window) == nil
        let foundNoStrip = FullScreenTitlebarReveal.appKitStrip(of: window) == nil
        #expect(madeNoOwner)
        #expect(foundNoStrip)
        #expect(FullScreenTitlebarReveal.lights(in: window) == nil)
        #expect(WindowTitlebar.trafficLightsFrame(in: window) == lights)
        FullScreenTitlebarReveal.stop(window)
        #expect(content.frame.origin == origin)
        #expect(changes == 0)
    }
}
