public import AppKit

/// Where every cmux-next window opens, so no window lands on a display the
/// user did not open it from.
///
/// Auxiliary windows (Site settings, Certificate Viewer, On-device site
/// data, debug windows) open centered over their parent shell window, on
/// its screen, clamped to that screen's visible frame. In an agent
/// screenshot launch (`CMUX_NEXT_TEST_WINDOW_SCREEN` with
/// `CMUX_NEXT_NO_ACTIVATE=1`) every window opens on the test screen instead
/// and never becomes key. The App sets ``testScreen`` and ``noActivate``
/// once at launch; the shell windows use ``screenIndex(test:parent:count:)``
/// too, so both follow one rule.
@MainActor
public struct WindowPlacement {
    public init() {}
    /// `CMUX_NEXT_TEST_WINDOW_SCREEN`: an `NSScreen.screens` index (0 is the
    /// menu-bar screen) or the last screen.
    public enum TestScreen: Sendable, Equatable {
        case index(Int)
        case last
    }

    /// Set by the App at launch; nil outside agent screenshot launches.
    public static var testScreen: TestScreen?
    /// `CMUX_NEXT_NO_ACTIVATE=1`: windows never take key or activate the app.
    public static var noActivate = false
    /// Offset between windows that would otherwise open on the same spot.
    public nonisolated static let cascadeStep: CGFloat = 24

    // MARK: Pure rules

    /// The screen index a window belongs on: the test screen when set (an
    /// index past the end means the last screen), else its parent's screen.
    public nonisolated static func screenIndex(test: TestScreen?, parent: Int?, count: Int) -> Int? {
        guard count > 0 else { return nil }
        switch test {
        case .last: return count - 1
        case .index(let index): return min(max(index, 0), count - 1)
        case nil: return parent.map { min(max($0, 0), count - 1) }
        }
    }

    /// AppKit frame for a window of `size` on the screen whose visible frame
    /// is `visible`: centered over `parentFrame` when the parent is on that
    /// screen, else centered on the screen; moved by `cascade` steps; always
    /// inside `visible`.
    public nonisolated static func frame(size: CGSize, parentFrame: CGRect?, visible: CGRect, cascade: Int = 0) -> CGRect {
        let width = min(size.width, visible.width)
        let height = min(size.height, visible.height)
        let anchor = parentFrame.flatMap { visible.intersects($0) ? $0 : nil } ?? visible
        let step = cascadeStep * CGFloat(max(cascade, 0))
        var x = anchor.midX - width / 2 + step
        var y = anchor.midY - height / 2 - step
        x = min(max(x, visible.minX), visible.maxX - width)
        y = min(max(y, visible.minY), visible.maxY - height)
        return CGRect(x: x.rounded(), y: y.rounded(), width: width, height: height)
    }

    /// A connected display as ``restoredFrame(_:display:displayFrame:screens:)`` sees it: its stable
    /// id (`WindowPlacementFallback.displayID(of:)`, a UUID that survives reconnects and
    /// rearranging), its whole frame and its visible frame, in AppKit points.
    public typealias RestoreScreen = (id: String?, frame: CGRect, visible: CGRect)

    /// Where a restored window opens (#25568, #74725), `screens` being today's displays, main first.
    ///
    /// - Its saved `display` is connected: the window opens on that display, wherever the display
    ///   sits in today's arrangement. `displayFrame` (that display's frame when the window was
    ///   saved) moves the saved frame along with the display, so a window keeps its place on an
    ///   external display that was dragged to another side of the built-in one, or plugged in at
    ///   another desk. It comes back exactly while that display shows most of it and its title bar
    ///   can be grabbed (``canGrabTitleBar(of:on:)``); else it is moved (and shrunk if needed)
    ///   inside that display, or centered there when it no longer overlaps it.
    /// - Its display is gone: moved (and shrunk if needed) onto the screen showing most of it, or
    ///   centered on the main screen when none shows it.
    /// - No display recorded (an older record): its frame comes back while a title bar can be
    ///   grabbed, else as for a display that is gone.
    ///
    /// With no screen the frame is kept.
    public nonisolated static func restoredFrame(_ frame: CGRect, display: String?, displayFrame: CGRect? = nil,
                                                 screens: [RestoreScreen]) -> CGRect {
        guard !screens.isEmpty else { return frame }
        let area = { (rect: CGRect) in rect.isNull ? 0 : rect.width * rect.height }
        let centered = { (size: CGSize, visible: CGRect) in
            let size = CGSize(width: min(size.width, visible.width), height: min(size.height, visible.height))
            return CGRect(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2, width: size.width, height: size.height)
        }
        if let display, let saved = screens.first(where: { $0.id == display }) {
            // The display moved in the arrangement since the save: the window moves with it.
            let placed = displayFrame.map { frame.offsetBy(dx: saved.frame.minX - $0.minX, dy: saved.frame.minY - $0.minY) } ?? frame
            let onSaved = area(saved.visible.intersection(placed))
            guard onSaved > 0 else { return centered(placed.size, saved.visible) }
            // Another screen shows more of it (the arrangement changed under an older record with no
            // display frame, or the main display changed): it goes back inside its own display.
            let mostlyOnSaved = screens.allSatisfy { area($0.visible.intersection(placed)) <= onSaved }
            if mostlyOnSaved, screens.contains(where: { canGrabTitleBar(of: placed, on: $0.visible) }) { return placed }
            return contain(placed, in: saved.visible)
        }
        if display == nil, screens.contains(where: { canGrabTitleBar(of: frame, on: $0.visible) }) { return frame }
        if let shown = screens.max(by: { area($0.visible.intersection(frame)) < area($1.visible.intersection(frame)) }),
           area(shown.visible.intersection(frame)) > 0 {
            return contain(frame, in: shown.visible)
        }
        return centered(frame.size, screens[0].visible)
    }

    /// The top 28 points of `frame` (its title bar) show at least 40 x 10 points on `visible`:
    /// enough to grab and drag.
    public nonisolated static func canGrabTitleBar(of frame: CGRect, on visible: CGRect) -> Bool {
        let titleBar = CGRect(x: frame.minX, y: frame.maxY - 28, width: frame.width, height: 28)
        let shown = visible.intersection(titleBar)
        return !shown.isNull && shown.width >= 40 && shown.height >= 10
    }

    /// `frame` moved (and shrunk if needed) inside `visible`, keeping its
    /// position where it already fits.
    public nonisolated static func contain(_ frame: CGRect, in visible: CGRect) -> CGRect {
        let width = min(frame.width, visible.width)
        let height = min(frame.height, visible.height)
        let x = min(max(frame.minX, visible.minX), visible.maxX - width)
        let y = min(max(frame.minY, visible.minY), visible.maxY - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }

    /// Where a window at `frame` slides, sideways only, so it no longer covers `avoid` (a pane showing what
    /// the person needs beside it), kept inside `visible`; nil when it covers none of `avoid` or stays put.
    /// Of the two sides that clear `avoid` it takes the smaller move; when neither fits on screen, the side
    /// that leaves more of `avoid` uncovered (the smaller move on a tie).
    public nonisolated static func sideStep(_ frame: CGRect, clearing avoid: CGRect, in visible: CGRect) -> CGPoint? {
        guard frame.intersects(avoid) else { return nil }
        let low = visible.minX, high = max(visible.maxX - frame.width, low)
        let left = min(max(avoid.minX - frame.width, low), high), right = min(max(avoid.maxX, low), high)
        let covered = { (x: CGFloat) in max(0, min(x + frame.width, avoid.maxX) - max(x, avoid.minX)) }
        let x = [left, right].min { (covered($0), abs($0 - frame.minX)) < (covered($1), abs($1 - frame.minX)) } ?? frame.minX
        return x.rounded() == frame.minX ? nil : CGPoint(x: x.rounded(), y: frame.minY)
    }

    // MARK: AppKit

    @MainActor
    private final class SlideState {
        var inFlight: Bool
        var restored = false
        init(inFlight: Bool) { self.inFlight = inFlight }
    }

    /// Puts tool window `window` and the shell window showing `pane` side by side: the shell window goes
    /// directly below `window` without the keys (it stays key and in front), and `window` slides off
    /// `pane` (``sideStep(_:clearing:in:)``, per the app's motion setting). The answer puts `window` back
    /// where it was, while it is still sliding there or still where this put it (the person did not move it).
    public static func sideBySide(_ window: NSWindow, besidePane pane: NSView) -> @MainActor () -> Void {
        guard let shell = pane.window, shell !== window, shell.isVisible, !shell.isMiniaturized, window.isVisible else { return {} }
        shell.order(.below, relativeTo: window.windowNumber)
        let avoid = shell.convertToScreen(pane.convert(pane.bounds, to: nil)), before = window.frame
        guard let visible = window.screen?.visibleFrame, let origin = sideStep(before, clearing: avoid, in: visible) else { return {} }
        let placed = CGRect(origin: origin, size: before.size)
        let animates = Motion.canAnimate(in: window.contentView) && Motion.overlays.duration(.panel, in: window.contentView?.window) > 0
        let state = SlideState(inFlight: animates)
        let slide = { @MainActor (window: NSWindow, frame: CGRect, done: (@MainActor @Sendable () -> Void)?) in
            Motion.overlays.animateTimed(.panel, in: window.contentView, { window.animator().setFrame(frame, display: true) }, completion: done)
        }
        slide(window, placed) { state.inFlight = false }
        return { [weak window] in
            guard !state.restored, let window, window.isVisible, state.inFlight || window.frame == placed else { return }
            state.restored = true
            state.inFlight = false
            slide(window, before, nil)
        }
    }

    /// Whether a shell window's frame is constrained to a screen: not while no display is connected.
    ///
    /// With no display, AppKit constrains a frame to an empty screen, so a window ordered in or
    /// resized drops to its minimum size below y 0, and that size is saved to its record. Shell
    /// windows keep the frame as given then, as ``restoredFrame(_:display:screens:)`` does with
    /// no screen.
    public static var constrainsToScreen: Bool { !NSScreen.screens.isEmpty }

    /// `frame` kept on the test screen in an agent screenshot launch
    /// (unchanged otherwise). Shell windows apply it to every frame they
    /// are given, so no creation or move path (tear-off, new window,
    /// move-window, restore) can put one on the user's display.
    public static func containedOnTestScreen(_ frame: CGRect) -> CGRect {
        let screens = NSScreen.screens
        guard let test = testScreen, let index = screenIndex(test: test, parent: nil, count: screens.count) else { return frame }
        return contain(frame, in: screens[index].visibleFrame)
    }

    /// The shell window an auxiliary window belongs to when the caller has
    /// none: the main window, else the key window's parent chain.
    public static func defaultParent() -> NSWindow? {
        var window = NSApp.mainWindow ?? NSApp.keyWindow
        while let parent = window?.parent { window = parent }
        return window
    }

    /// The screen a window opened from `parent` belongs on: its parent's, else the launch display
    /// (`LaunchDisplay`, #51115), else the main screen.
    public static func targetScreen(parent: NSWindow?) -> NSScreen? {
        let screens = NSScreen.screens
        let parentScreen = parent?.screen.flatMap { screen in screens.firstIndex { $0 === screen } }
        let launchScreen = LaunchDisplay.current?.screenIndex(builtIn: screens.map(LaunchDisplay.isBuiltIn))
        let mainScreen = NSScreen.main.flatMap { main in screens.firstIndex { $0 === main } }
        let index = screenIndex(test: testScreen, parent: ownerScreen(parent: parentScreen, launch: launchScreen, main: mainScreen), count: screens.count)
        return index.map { screens[$0] }
    }

    /// The screen index a window with no test screen belongs on: its parent's, else the launch
    /// display's (an inactive app has no main window, and `NSScreen.main` is then the person's
    /// display, #51115), else the main screen's, else the first.
    public nonisolated static func ownerScreen(parent: Int?, launch: Int?, main: Int?) -> Int {
        parent ?? launch ?? main ?? 0
    }

    /// Lets Auto Layout resize the window to its content first (a window
    /// whose constraints need more room grows now, not after placement), so
    /// the placed frame is the final one.
    private static func fitToContent(_ window: NSWindow) {
        window.contentView?.layoutSubtreeIfNeeded()
    }

    /// Places `window` for `parent` (unless it is already on screen) and
    /// orders it in: key and front normally; under no-activate front on
    /// the test screen or behind everything, never key. `intent` `.bringForward`
    /// (a window automation opened) orders it in front of the app's windows without the keys.
    public static func present(_ window: NSWindow, parent: NSWindow? = nil, intent: WindowActivation.Intent = .present) {
        let parent = parent ?? defaultParent()
        if !window.isVisible, let screen = targetScreen(parent: parent) {
            fitToContent(window)
            let parentFrame = parent?.screen === screen ? parent?.frame : nil
            var cascade = 0
            var frame = Self.frame(size: window.frame.size, parentFrame: parentFrame, visible: screen.visibleFrame)
            // Windows of any height whose top-left corner is taken.
            let taken = NSApp.windows.filter { $0 !== window && $0 !== parent && $0.isVisible }
                .map { CGPoint(x: $0.frame.minX, y: $0.frame.maxY) }
            while taken.contains(CGPoint(x: frame.minX, y: frame.maxY)), cascade < 12 {
                cascade += 1
                frame = Self.frame(size: window.frame.size, parentFrame: parentFrame, visible: screen.visibleFrame, cascade: cascade)
            }
            window.setFrame(frame, display: false)
        }
        WindowActivation.show(window, intent)
    }
}
