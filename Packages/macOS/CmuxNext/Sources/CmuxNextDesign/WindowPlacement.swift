public import AppKit
import CCmuxLaunchShellFFI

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
    /// A new shell window's size when it has no saved frame (a fresh launch, a new person's first window
    /// after the cmux 2.0 walk), centered by ``frame(size:parentFrame:visible:cascade:)`` and kept inside
    /// the visible frame: a landscape window on every display, portrait ones included.
    public nonisolated static let newWindowSize = CGSize(width: 1100, height: 720)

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

    /// Where a restored window opens (#25568), `screens` being (display id, visible frame), main
    /// first. Its saved `frame` comes back exactly while its `display` is connected (or was never
    /// recorded) and its title bar can be grabbed (``canGrabTitleBar(of:on:)``). A window whose
    /// display is gone, or that hangs off every screen, is moved (and shrunk if needed) onto the
    /// screen showing most of it; one no screen shows is centered on its saved display, else the
    /// main screen. With no screen the frame is kept.
    public nonisolated static func restoredFrame(_ frame: CGRect, display: String?,
                                                 screens: [(id: String?, visible: CGRect)]) -> CGRect {
        let saved = display.flatMap { id in screens.firstIndex { $0.id == id } }
        let visible = screens.map { unsafeBitCast($0.visible, to: CmuxLaunchShellRect.self) } // CGRect is four doubles, as the C struct
        return unsafeBitCast(cmux_launch_shell_restored_frame(unsafeBitCast(frame, to: CmuxLaunchShellRect.self), visible, visible.count, saved ?? -1, display != nil && saved == nil), to: CGRect.self)
    }

    /// The launch window goes to its saved `frame` on today's displays, unless it already drew on
    /// screen where Rust says it stays (`keeps_shown_frame`): it opened at the layout cache's
    /// frame, and moving it after its first paint is the relaunch move (Leo, 2026-11-27: "look like
    /// as it was asap").
    @discardableResult public static func placeLaunch(_ window: NSWindow?, at frame: CGRect, display: String?, defaultSize: CGSize) -> Bool {
        let visible = WindowPlacementFallback.visible(frame, display: display)
        let target = LaunchDisplay.placed(visible, defaultSize: defaultSize) ?? visible
        let screens = NSScreen.screens.map { unsafeBitCast($0.visibleFrame, to: CmuxLaunchShellRect.self) }
        if let window, window.isVisible, cmux_launch_shell_keeps_shown_frame(unsafeBitCast(window.frame, to: CmuxLaunchShellRect.self), unsafeBitCast(target, to: CmuxLaunchShellRect.self), screens, screens.count) { return false }
        return LayoutCacheWindow.place(window, at: target)
    }

    /// The top 28 points of `frame` (its title bar) show at least 40 x 10 points on `visible`:
    /// enough to grab and drag.
    public nonisolated static func canGrabTitleBar(of frame: CGRect, on visible: CGRect) -> Bool {
        cmux_launch_shell_can_grab_title_bar(unsafeBitCast(frame, to: CmuxLaunchShellRect.self), unsafeBitCast(visible, to: CmuxLaunchShellRect.self))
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
