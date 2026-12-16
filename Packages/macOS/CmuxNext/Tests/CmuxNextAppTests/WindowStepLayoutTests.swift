import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDesign
@testable import CmuxNextLayout
import CmuxNextTestSupport
import Testing

/// A window live resize lays the workspace out once per displayed frame (``WindowStepLayout``), not once per mouse
/// event. AppKit lays the window's views out inside each step's `setFrame`, and a step the next queued event cut before
/// its Core Animation commit was never shown: with eight any-content panes the steps chained 2-7 per commit and the
/// window edge missed a third of the display's refreshes (rl-atomic floor bench, s8 window drag, 2026-12-15).
@MainActor @Suite(.serialized, .closesItsWindows) struct WindowStepLayoutTests {
    /// A window whose live resize the test sets (`NSWindow.inLiveResize` is true only while a person drags an edge).
    final class LiveResizeWindow: NSWindow {
        var isLive = false
        override var inLiveResize: Bool { isLive }
    }

    final class Panes: LayoutPaneContentProvider {
        func makeContentView(for pane: CmuxNextLayout.PaneID) -> NSView { NSView() }
    }

    struct Rig {
        let window: LiveResizeWindow
        let root: LayoutRootView
        let screen: ScreenContentView
        let provider: Panes

        /// One mouse event's step of an edge drag: AppKit sets the window's frame and lays its views out inside
        /// `setFrame` (`ShellWindow.setFrame` runs it in ``WindowStepLayout/step(_:_:)``).
        func step(width: CGFloat) {
            WindowStepLayout.step(window) {
                window.setFrame(NSRect(x: window.frame.minX, y: window.frame.minY, width: width, height: 700), display: false)
                window.contentView?.layoutSubtreeIfNeeded()
            }
        }

        /// The display cycle's layout pass, before the transaction commits.
        func displayCycle() { window.contentView?.layoutSubtreeIfNeeded() }
    }

    func makeRig() throws -> Rig {
        let window = LiveResizeWindow(contentRect: NSRect(x: -4000, y: -4000, width: 1000, height: 700),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let provider = Panes()
        let model = LayoutModel(screens: LiveResizeTrackingTests.split(0.5), activeScreenID: "s", focusedPane: "p1")
        let root = LayoutRootView(model: model, contentProvider: provider)
        window.contentView = root
        root.layoutSubtreeIfNeeded()
        root.driver.isManual = true
        let screen = try #require(root.screenViews["s"])
        try #require(screen.frame.size == root.bounds.size, "SETUP: the screen is not at the root's size")
        return Rig(window: window, root: root, screen: screen, provider: provider)
    }

    /// Three events in one displayed frame lay the workspace out once, at the newest size, in the display cycle; the
    /// steps themselves leave it for that pass.
    @Test func stepsInOneFrameLayTheWorkspaceOutOnceAtTheNewestSize() throws {
        let on = WindowStepLayout.isOn
        defer { WindowStepLayout.isOn = on }
        let rig = try makeRig()
        defer { rig.window.close() }
        rig.window.isLive = true
        defer { rig.window.isLive = false }

        // What one step costs when it lays out inside `setFrame`, as before.
        WindowStepLayout.isOn = false
        let costBefore = rig.screen.reconcilePasses
        rig.step(width: 1040)
        let perStep = rig.screen.reconcilePasses - costBefore
        try #require(perStep > 0, "SETUP: a step laid out nothing")
        try #require(rig.screen.frame.width == 1040, "SETUP: a step that lays out left the screen \(rig.screen.frame.width) wide")

        WindowStepLayout.isOn = true
        let before = rig.screen.reconcilePasses
        for width in [1080.0, 1130, 1170] { rig.step(width: width) }
        #expect(rig.screen.reconcilePasses == before, "the steps laid the workspace out \(rig.screen.reconcilePasses - before) times before the frame showed")
        #expect(rig.screen.frame.width == 1040, "a step fit the screen to \(rig.screen.frame.width) inside setFrame")
        #expect(rig.root.needsLayout, "the steps left no layout for the display cycle: the workspace stays at the old size")

        rig.displayCycle()
        #expect(rig.screen.frame.size == rig.root.bounds.size, "the display cycle left the screen at \(rig.screen.frame.size), the window is \(rig.root.bounds.size)")
        #expect(rig.root.bounds.width == 1170)
        let passes = rig.screen.reconcilePasses - before
        #expect(passes > 0 && passes <= perStep, "three steps in one frame laid out \(passes) passes, one step's is \(perStep)")
    }

    /// Out of a live resize (a zoom, a socket's frame, a restore) the frame change lays out in `setFrame`, as AppKit asks.
    @Test func aFrameChangeOutOfALiveResizeLaysOutAtOnce() throws {
        let on = WindowStepLayout.isOn
        defer { WindowStepLayout.isOn = on }
        WindowStepLayout.isOn = true
        let rig = try makeRig()
        defer { rig.window.close() }
        rig.step(width: 1210)
        #expect(rig.screen.frame.width == 1210, "a frame change out of a live resize waited for the display cycle")
    }

    /// A step of one window defers that window's layout only: a workspace in another window lays out when asked.
    @Test func aStepDefersOnlyItsOwnWindow() throws {
        let on = WindowStepLayout.isOn
        defer { WindowStepLayout.isOn = on }
        WindowStepLayout.isOn = true
        let resized = try makeRig(), other = try makeRig()
        defer { resized.window.close(); other.window.close() }
        resized.window.isLive = true
        defer { resized.window.isLive = false }
        WindowStepLayout.step(resized.window) {
            other.window.setFrame(NSRect(x: -4000, y: -4000, width: 1250, height: 700), display: false)
            other.window.contentView?.layoutSubtreeIfNeeded()
        }
        #expect(other.screen.frame.width == 1250, "another window's layout waited for the resized window's display cycle")
    }

    /// A step an exception cut short (AppKit catches it inside `setFrame`, so the step's end never runs) holds only
    /// while its event does: the window's later layouts run, and the next event's step lays its views out again.
    @Test func aStepCutShortEndsWithItsEvent() throws {
        let on = WindowStepLayout.isOn, events = WindowStepLayout.currentEvent
        defer { WindowStepLayout.isOn = on; WindowStepLayout.currentEvent = events }
        WindowStepLayout.isOn = true
        let rig = try makeRig()
        defer { rig.window.close() }
        rig.window.isLive = true
        defer { rig.window.isLive = false }
        let first = try #require(NSEvent.mouseEvent(with: .leftMouseDragged, location: .zero, modifierFlags: [], timestamp: 1,
                                                    windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        let next = try #require(NSEvent.mouseEvent(with: .leftMouseDragged, location: .zero, modifierFlags: [], timestamp: 2,
                                                   windowNumber: 0, context: nil, eventNumber: 2, clickCount: 1, pressure: 1))
        var current: NSEvent? = first
        WindowStepLayout.currentEvent = { current }

        // The step opens and its `setFrame` never returns to end it.
        try #require(WindowStepLayout.begin(rig.window), "SETUP: no step opened")
        rig.window.setFrame(NSRect(x: -4000, y: -4000, width: 1090, height: 700), display: false)
        rig.window.contentView?.layoutSubtreeIfNeeded()
        try #require(rig.screen.frame.width != 1090, "SETUP: the open step did not defer the layout")

        current = next
        rig.root.needsLayout = true
        rig.window.contentView?.layoutSubtreeIfNeeded()
        #expect(rig.screen.frame.width == 1090, "the cut step still defers the window's layout after its event")
        rig.step(width: 1150)
        rig.displayCycle()
        #expect(rig.screen.frame.size == rig.root.bounds.size, "after the cut step the screen stayed at \(rig.screen.frame.size), the window is \(rig.root.bounds.size)")
        #expect(rig.root.bounds.width == 1150)
    }
}
