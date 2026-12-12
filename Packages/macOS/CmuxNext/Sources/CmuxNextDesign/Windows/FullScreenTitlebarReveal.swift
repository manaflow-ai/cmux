public import AppKit
import QuartzCore

/// A full screen window's own top row, kept in view while the menu bar shows.
///
/// While a window is in full screen and the pointer rests on the screen's top edge, AppKit slides its titlebar window
/// (`NSToolbarFullScreenWindow`, ``WindowOverlayHost/isAppKitChrome(_:)``) down under the menu bar: an opaque strip as
/// tall as a titlebar (``TrafficLightsLine/nativeTitlebarHeight``) that holds only the three window buttons. A window
/// whose content is full size keeps its top row (the toolbar band, the sidebar's +, the tab pills) at the content's
/// top, so the menu bar and that strip covered the whole row, and part of the address row under it, for as long as the
/// menu bar showed (the user's recording of a full screen window: an empty grey bar with three buttons where the tabs
/// were).
///
/// While the strip is out, three things change, and all three go back when it leaves:
/// - the window's content view moves down by what the menu bar covers of the window, so the top row starts under the
///   menu bar. It is moved, never resized: no pane changes its size and no terminal reflows;
/// - the strip shows only its three buttons (a mask on its top view's layer), so the row shows through the rest of it;
/// - the row makes room for the buttons as it does in a window that is not in full screen:
///   ``WindowTitlebar/trafficLightsFrame(in:)`` answers with their place on the row's line (``lights(in:)``).
///
/// It changes nothing when any of this does not hold: the window is in full screen, the titlebar is minimal with the tab
/// bars on top (the only layout with such a row), the menu bar hides in full screen (with a menu bar that never hides
/// the strip never leaves, and that layout is left as it is), AppKit's strip is found under its known class, and the
/// strip, its buttons and the content view are where a menu bar strip puts them (``plan(window:strip:shows:buttons:)``).
/// Launching the app with `CMUX_NEXT_FULLSCREEN_TOP_ROW=0` turns all of it off.
///
/// It hears the strip move through the window's ``TrafficLightsOwner``, which already hears the lights' frames: AppKit
/// slides the strip by setting its container's frame, once per step. The window's delegate starts it when a full
/// screen transition ends (``follow(_:onChange:)``) and stops it when the window starts to leave full screen or closes
/// (``stop(_:)``), which puts everything back.
@MainActor
public final class FullScreenTitlebarReveal {
    /// False when the app was launched with `CMUX_NEXT_FULLSCREEN_TOP_ROW=0`: nothing follows any strip then.
    nonisolated static let asked = ProcessInfo.processInfo.environment["CMUX_NEXT_FULLSCREEN_TOP_ROW"] != "0"

    /// What a strip that is out asks of its window, in points.
    nonisolated struct Plan: Equatable, Sendable {
        /// How far down the content view goes: what the menu bar covers of the window's top. 0 when the strip starts
        /// at the window's top edge or above it (a display whose menu bar has its own band above the window).
        var drop: CGFloat
        /// The buttons' left edge, from the window's left edge.
        var lightsMinX: CGFloat
        /// The size of the buttons together.
        var lightsSize: CGSize
        /// The buttons' frames on screen: all the strip still shows.
        var holes: [CGRect]
    }

    /// The most a menu bar may cover of a window for the content to follow it: two titlebars' height. A strip further
    /// down is no menu bar strip this knows, and nothing moves.
    nonisolated static let greatestDrop = 2 * TrafficLightsLine.nativeTitlebarHeight

    /// What a strip asks of the window under it, all in screen coordinates: `window` is the window's frame, `strip`
    /// the frame of the strip's container, `shows` the part of the container that is not clipped away, and `buttons`
    /// the window buttons' frames. Nil when the strip is away (none of it shows over the window) or is not a menu bar
    /// strip as this knows one: no button, a button larger than a titlebar or outside the window's width, or a strip
    /// more than ``greatestDrop`` below the window's top.
    nonisolated static func plan(window: CGRect, strip: CGRect, shows: CGRect, buttons: [CGRect]) -> Plan? {
        let side = TrafficLightsLine.nativeTitlebarHeight
        guard !window.isEmpty, !strip.isEmpty, !shows.intersection(window).isEmpty, let first = buttons.first,
              buttons.allSatisfy({ $0.width > 0 && $0.height > 0 && $0.width <= side && $0.height <= side }) else { return nil }
        let lights = buttons.dropFirst().reduce(first) { $0.union($1) }
        let below = window.maxY - strip.maxY
        guard lights.minX >= window.minX, lights.maxX <= window.maxX, below <= greatestDrop else { return nil }
        return Plan(drop: max(0, below), lightsMinX: lights.minX - window.minX, lightsSize: lights.size, holes: buttons)
    }

    /// The buttons' frame the top row makes room for, in window coordinates: `minX` from the window's left edge, and
    /// centered where macOS centers them in its titlebar, half of ``TrafficLightsLine/nativeTitlebarHeight`` below
    /// `contentTop` (the content view's top edge). That is the line a full screen window's top row already keeps
    /// (``WindowTitlebar/lightsCenterY(in:content:)``), so the row moves sideways only and no card moves or resizes.
    nonisolated static func lights(minX: CGFloat, size: CGSize, contentTop: CGFloat) -> CGRect {
        CGRect(x: minX, y: contentTop - TrafficLightsLine.nativeTitlebarHeight / 2 - size.height / 2, width: size.width, height: size.height)
    }

    /// AppKit's strip as this reads it: its window, the container AppKit slides, the window buttons in it, and
    /// whether the strip's window shows at all.
    struct Strip {
        var window: NSWindow
        var container: NSView
        var buttons: [NSView]
        var isShown: Bool
    }

    /// The switch (``asked``); a seam for tests.
    var isOn = FullScreenTitlebarReveal.asked

    /// Whether `window` is one this changes: in full screen, with a minimal titlebar and the tab bars on top, and a
    /// menu bar that hides in full screen (the system's own setting, read where the system keeps it). A seam for
    /// tests: a test window is never in full screen.
    var applies: (NSWindow) -> Bool = { window in
        let settings = DesignSettings.shared
        return window.styleMask.contains(.fullScreen) && settings.titlebar == .minimal && settings.tabBarPosition == .top
            && !UserDefaults.standard.bool(forKey: "AppleMenuBarVisibleInFullscreen")
    }

    /// AppKit's strip over `window`, nil when there is none. A seam for tests: AppKit's class is private.
    var strip: (NSWindow) -> Strip? = { FullScreenTitlebarReveal.appKitStrip(of: $0) }

    /// What the window's delegate asked to run when the room the top row leaves for the buttons changes; nil while
    /// nothing is followed.
    private var onChange: (() -> Void)?
    /// True inside ``sample(_:hearing:)``: a frame change its own work causes does not start another.
    private var isSampling = false

    /// The room the top row leaves for the buttons.
    private struct Shown: Equatable {
        var minX: CGFloat
        var size: CGSize
    }
    private var shown: Shown?

    /// The strip as it was before it showed only its buttons.
    private struct Before {
        weak var window: NSWindow?
        weak var top: NSView?
        let mask: CAShapeLayer
        let earlierMask: CALayer?
        let isOpaque: Bool
        let backgroundColor: NSColor?
        let hasShadow: Bool
    }
    private var before: Before?
    /// The buttons' frames in the strip's mask, as last set; empty while the strip is as AppKit made it.
    private(set) var holes: [CGRect] = []

    /// The content view while it is down: where it rests, and how far down it is.
    private struct Moved {
        weak var view: NSView?
        var rest: CGPoint
        var drop: CGFloat
    }
    private var moved: Moved?
    /// Something else placed the content view while it was down (AppKit laid its frame view out): it stays where
    /// that left it until the strip is away. Placing it again in the same turn could answer AppKit's layout forever.
    private var leavesContent = false

    init() {}

    /// Follows AppKit's strip over `window` for as long as it stays in full screen, and stops when it is not
    /// (``stop(_:)``): call it when a full screen transition ends, either way. `onChange` runs each time the room the
    /// top row leaves for the window buttons changes (the strip came out, or left): the caller lays out what reads
    /// ``WindowTitlebar/trafficLightsFrame(in:)`` outside the content view's own layout, which is asked for here.
    public static func follow(_ window: NSWindow, onChange: @escaping () -> Void) {
        guard asked, window.styleMask.contains(.fullScreen) else { return stop(window) }
        let owner = TrafficLightsOwner.of(window)
        owner.fullScreenTitlebar.follow(window, hearing: owner, onChange: onChange)
    }

    /// Stops following `window`'s strip and puts back all that was changed: the content view where it rests, the
    /// strip as AppKit made it, no room for the buttons. Call it when the window starts to leave full screen and when
    /// it closes; it does nothing for a window that was not followed.
    public static func stop(_ window: NSWindow) {
        TrafficLightsOwner.existing(window)?.fullScreenTitlebar.end(window)
    }

    /// `window`'s children changed: AppKit may have added its strip since the last look.
    static func childWindowsDidChange(of window: NSWindow) {
        guard let owner = TrafficLightsOwner.existing(window) else { return }
        owner.fullScreenTitlebar.sample(window, hearing: owner)
    }

    /// The window buttons' frame in `window`'s coordinates while AppKit's strip is out over it, nil at any other time.
    static func lights(in window: NSWindow) -> CGRect? {
        TrafficLightsOwner.existing(window)?.fullScreenTitlebar.room(in: window)
    }

    /// ``follow(_:onChange:)`` for this window's own follower, with `owner` hearing the strip's views.
    func follow(_ window: NSWindow, hearing owner: TrafficLightsOwner, onChange: @escaping () -> Void) {
        guard isOn else { return end(window) }
        self.onChange = onChange
        sample(window, hearing: owner)
    }

    /// ``stop(_:)`` for this window's own follower.
    func end(_ window: NSWindow) {
        guard onChange != nil else { return }
        onChange = nil // first: leaving puts everything back without a callback
        putBack(window)
    }

    /// ``lights(in:)`` for this window's own follower: the room last made, on the line under the content's top now.
    func room(in window: NSWindow) -> CGRect? {
        guard let shown, let content = window.contentView else { return nil }
        return Self.lights(minX: shown.minX, size: shown.size, contentTop: content.convert(content.bounds, to: nil).maxY)
    }

    /// Reads the strip and makes the window match it: out, the content is under the menu bar, the strip shows only
    /// its buttons and the row leaves room for them; away, or not readable, everything is back. `owner` hears the
    /// strip's views from here on, so AppKit's next step of the slide comes back here in AppKit's own call.
    func sample(_ window: NSWindow, hearing owner: TrafficLightsOwner) {
        guard onChange != nil, !isSampling else { return }
        isSampling = true
        defer { isSampling = false }
        guard isOn, applies(window), let strip = self.strip(window) else { return putBack(window) }
        owner.watch(container: strip.container, buttons: Self.heard(of: strip), in: strip.window)
        guard strip.isShown, let content = window.contentView, let plan = Self.plan(of: strip, over: window),
              showOnlyButtons(of: strip, at: plan.holes) else { return putBack(window) }
        move(content, down: plan.drop)
        let room = Shown(minX: plan.lightsMinX, size: plan.lightsSize)
        guard shown != room else { return }
        shown = room
        content.needsLayout = true
        onChange?()
    }

    /// AppKit's strip over `window`: the window its close button is in, when that is AppKit's full screen titlebar
    /// window and a child of `window`, with the button's view and the container above it.
    static func appKitStrip(of window: NSWindow) -> Strip? {
        guard let close = window.standardWindowButton(.closeButton), let stripWindow = close.window, stripWindow !== window,
              stripWindow.parent === window, WindowOverlayHost.isAppKitChrome(stripWindow),
              let titlebar = close.superview, let container = titlebar.superview else { return nil }
        var buttons: [NSView] = []
        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            if let button = window.standardWindowButton(type), button.superview === titlebar, !button.isHidden { buttons.append(button) }
        }
        let isShown = stripWindow.isVisible && stripWindow.alphaValue > 0 && !container.isHiddenOrHasHiddenAncestor
        return Strip(window: stripWindow, container: container, buttons: buttons, isShown: isShown)
    }

    /// The views besides the container whose frame changes tell of the strip moving: its buttons and every view above
    /// the container. The container and the buttons are the ones the owner hears in a window that is not in full
    /// screen too; the views above the container never leave the strip's window, so the owner lets go of them at its
    /// next placement in the window (it keeps only views of the window it places in).
    private static func heard(of strip: Strip) -> [NSView] {
        var views = strip.buttons
        var above = strip.container.superview
        while let view = above {
            views.append(view)
            above = view.superview
        }
        return views
    }

    /// ``plan(window:strip:shows:buttons:)`` from the strip's views as they are now. What shows of the container is
    /// what its superviews leave of it and its own window holds: a view draws nothing outside its window, whether or
    /// not a view above it clips.
    private static func plan(of strip: Strip, over window: NSWindow) -> Plan? {
        let container = strip.container
        guard container.window === strip.window else { return nil }
        let buttons = strip.buttons.filter { $0.window === strip.window }.map { onScreen($0.bounds, of: $0, in: strip.window) }
        let shows = onScreen(container.visibleRect, of: container, in: strip.window).intersection(strip.window.frame)
        return plan(window: window.frame, strip: onScreen(container.bounds, of: container, in: strip.window), shows: shows, buttons: buttons)
    }

    private static func onScreen(_ rect: CGRect, of view: NSView, in window: NSWindow) -> CGRect {
        window.convertToScreen(view.convert(rect, to: nil))
    }

    /// Leaves of the strip only its buttons (`holes`, screen coordinates): a mask on the layer of the strip window's
    /// top view, with the window see-through around it. False, with nothing changed, when that view has no layer or
    /// is flipped (not a frame view as AppKit makes them, so where a mask's points land is not known).
    private func showOnlyButtons(of strip: Strip, at holes: [CGRect]) -> Bool {
        var top = strip.container
        while let above = top.superview { top = above }
        guard !top.isFlipped, let layer = top.layer else { return false }
        if let before, before.window !== strip.window || before.top !== top { putStripBack() }
        if before == nil {
            before = Before(window: strip.window, top: top, mask: CAShapeLayer(), earlierMask: layer.mask, isOpaque: strip.window.isOpaque,
                            backgroundColor: strip.window.backgroundColor, hasShadow: strip.window.hasShadow)
            strip.window.isOpaque = false
            strip.window.backgroundColor = .clear
            strip.window.hasShadow = false
        }
        guard let mask = before?.mask else { return false }
        let bounds = layer.bounds
        let inMask = holes.map { top.convert(strip.window.convertFromScreen($0), from: nil).offsetBy(dx: -bounds.minX, dy: -bounds.minY) }
        guard inMask != self.holes || mask.frame != bounds || layer.mask !== mask else { return true }
        let path = CGMutablePath()
        for hole in inMask { path.addEllipse(in: hole) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mask.contentsScale = strip.window.backingScaleFactor
        mask.frame = bounds
        mask.path = path
        layer.mask = mask
        CATransaction.commit()
        self.holes = inMask
        return true
    }

    /// The strip as AppKit made it. Each thing goes back only while it is still as this left it.
    private func putStripBack() {
        guard let before else { return }
        self.before = nil
        holes = []
        if let layer = before.top?.layer, layer.mask === before.mask {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.mask = before.earlierMask
            CATransaction.commit()
        }
        guard let window = before.window else { return }
        if !window.hasShadow { window.hasShadow = before.hasShadow }
        if window.backgroundColor == NSColor.clear { window.backgroundColor = before.backgroundColor }
        if !window.isOpaque { window.isOpaque = before.isOpaque }
    }

    /// Puts `content` `drop` points below where it rests. Its frame's origin only: its size, and with it every pane's,
    /// stays.
    private func move(_ content: NSView, down drop: CGFloat) {
        if let moved, moved.view !== content { putContentBack() }
        if let moved, !Self.isPlaced(content, at: moved.rest, down: moved.drop) {
            self.moved = nil
            leavesContent = true
        }
        guard !leavesContent, drop != (moved?.drop ?? 0) else { return }
        let rest = moved?.rest ?? content.frame.origin
        moved = drop > 0 ? Moved(view: content, rest: rest, drop: drop) : nil
        content.setFrameOrigin(Self.origin(rest, down: drop, in: content))
    }

    /// The content view where it rests, when it is still where this put it.
    private func putContentBack() {
        if let moved, let content = moved.view, Self.isPlaced(content, at: moved.rest, down: moved.drop) { content.setFrameOrigin(moved.rest) }
        moved = nil
        leavesContent = false
    }

    private static func origin(_ rest: CGPoint, down drop: CGFloat, in content: NSView) -> CGPoint {
        CGPoint(x: rest.x, y: rest.y + (content.superview?.isFlipped == true ? drop : -drop))
    }

    private static func isPlaced(_ content: NSView, at rest: CGPoint, down drop: CGFloat) -> Bool {
        let expected = origin(rest, down: drop, in: content), now = content.frame.origin
        return abs(now.x - expected.x) < 0.01 && abs(now.y - expected.y) < 0.01
    }

    /// Everything back: the strip as AppKit made it, the content view where it rests, no room for the buttons.
    private func putBack(_ window: NSWindow) {
        putStripBack()
        putContentBack()
        guard shown != nil else { return }
        shown = nil
        window.contentView?.needsLayout = true
        onChange?()
    }
}
