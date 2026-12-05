public import AppKit
import CmuxNextWakeups
public import CmuxNextDesignTokens

/// The app's one tooltip (Leo, 2026-10-12: no stock macOS bubble). A view sets `themedToolTip`
/// (`.themedHelp` in SwiftUI); hovering it shows this tooltip below the view, kept on screen, with
/// AppKit's hover intent (Leo, 2026-10-14; `HoverIntent`): the first waits `tooltipDelay`, a
/// neighbor's then shows at once while the group is warm, and a control that shows its own text
/// (a titled button, a label) shows none. Each shows and goes in one frame, as the pages' do. It draws in the view's
/// theme scope on the shared overlay glass (`Glass.makeOverlayPanel`, the hover cards' too; a small
/// tight shadow) under the legibility tint (`TooltipSurface.tint`): the text, then the shortcut's
/// keycap (``TooltipContentView``, ``TooltipMetrics``). Pages draw the same tooltip
/// (webviews/src/ui/titleTooltips.ts, `.ui-tooltip`), and a page's tooltip past its window's edge is
/// this one (``showExternal(text:shortcut:anchor:preferAbove:in:)``). A click, a key, a scroll or
/// the app going inactive puts it away.
@MainActor
public final class TooltipPresenter {
    public static let shared = TooltipPresenter()
    /// Room kept between the tooltip and the screen's edges, and its gap from the view.
    static var edge: CGFloat { TooltipMetrics.edge }
    static var gap: CGFloat { TooltipMetrics.gap * TooltipContentView.scale }

    /// How often a shown tooltip checks that its view is still under the pointer and on screen (a view
    /// removed, hidden or scrolled away sends no exit). Only while one is on screen.
    static let recheck: Duration = .milliseconds(500)
    /// How long the scrolling stays still before the row under the pointer shows its tooltip.
    static let scrollQuiet: Duration = .milliseconds(150)

    private let checker: DemandTimer
    private let quiet: DemandTimer
    /// The hover intent's one timer: the initial delay, then the warm group's cool-down.
    private let intentTimer: DemandTimer
    private var intent = HoverIntent<ObjectIdentifier>(delay: HoverIntentTiming.standard.tooltipDelay,
                                                       warmFor: HoverIntentTiming.standard.tooltipWarm)
    /// The timing to use instead of the tunables' (tests).
    var timing: HoverIntentTiming?
    /// The tooltip the pointer rests on, shown or waiting for its delay (read by tests).
    private(set) weak var candidate: TooltipTracker?
    /// A scroll is under way: rows pass under the pointer, and none shows its tooltip.
    private var scrolling = false
    private(set) lazy var panel = TooltipPanel()
    /// Trackers the pointer is inside (entered, not exited); the deepest one with text shows.
    private var inside: [TooltipTracker] = []
    private weak var current: TooltipTracker?
    private var monitor: Any?

    /// The text and shortcut on screen, nil while hidden (tests and debug).
    public private(set) var shown: (text: String, shortcut: String?)?
    /// The anchor (screen) the shown tooltip was placed at: it stays there while the layout under it
    /// shifts (Leo 2026-11-24: "affected by layout shifts when it shouldnt be"), and moves only when the
    /// pointer takes another target. Nil while hidden.
    private(set) var placedAnchor: NSRect?

    init(clock: any Clock<Duration> = ContinuousClock()) {
        checker = DemandTimer(owner: "tooltip-check", clock: clock)
        quiet = DemandTimer(owner: "tooltip-scroll", clock: clock)
        intentTimer = DemandTimer(owner: "tooltip-intent", clock: clock)
    }

    /// The pointer entered a tooltip's view or region.
    func enter(_ tracker: TooltipTracker) {
        if !inside.contains(where: { $0 === tracker }) { inside.append(tracker) }
        resolve()
    }

    /// Its view went from clear to drawn: with the pointer already inside, it takes part in the pick now.
    func drawn(_ tracker: TooltipTracker) {
        guard inside.contains(where: { $0 === tracker }) else { return }
        resolve()
    }

    /// The pointer left it.
    func exit(_ tracker: TooltipTracker) {
        inside.removeAll { $0 === tracker }
        resolve()
    }

    /// A tooltip's text changed: the shown one shows the new text where it is, or hides when it has none.
    /// A relayout that sets the same text again (a row reconfigured as the list shifts) changes nothing:
    /// the tooltip keeps its place, never re-placed at where its view moved to.
    func changed(_ tracker: TooltipTracker) {
        guard tracker === current else { return }
        if tracker.text == nil {
            exit(tracker)
        } else if let shown {
            guard shown.text != tracker.text || shown.shortcut != tracker.shortcut else { return }
            show(at: placedAnchor)
        }
    }

    /// Puts the tooltip away; nothing shows again until the pointer enters another view, and the
    /// next one waits the full delay (a click or a key ends the warm group, as in AppKit).
    public func dismiss() {
        inside.removeAll()
        candidate = nil
        run(intent.dismiss())
        hide(immediately: true)
    }

    /// A scroll-wheel event: the tooltip goes, and the rows that pass under the pointer show none
    /// (shown at once, each flashed by). Once the scrolling stops, the row under the pointer shows its.
    func scrolled() {
        if !scrolling {
            dismiss()
            scrolling = true
            watch()
        }
        quiet.schedule(after: Self.scrollQuiet) { @MainActor [weak self] in
            guard let self else { return }
            scrolling = false
            resolve()
            if inside.isEmpty, !scrolling { unwatch() }
        }
    }

    /// Picks the deepest tooltip under the pointer and hands it to the hover intent, which shows it
    /// after the delay or at once while warm.
    private func resolve() {
        inside.removeAll { $0.view == nil || $0.text == nil }
        guard !scrolling else { return }
        // The deepest tooltip under the pointer; when its control's label already names it, none
        // (not an ancestor's instead, as pages do). AppKit can report a view's visible rect past
        // its bounds, so its area is entered far from the view (the sidebar's bottom item, over the
        // whole sidebar): only those whose view is under the pointer compete, when it is known.
        let target = Self.pick(inside)
        candidate = target
        if target != nil { watch() }
        let timing = self.timing ?? .current
        intent.delay = timing.tooltipDelay
        intent.warmFor = timing.tooltipWarm
        run(intent.hover(target.map(ObjectIdentifier.init)))
        if target == nil, inside.isEmpty, shown == nil, !intent.isWarm { unwatch() }
    }

    private func run(_ effects: [HoverIntent<ObjectIdentifier>.Effect]) {
        for effect in effects {
            switch effect {
            case .schedule(let token, let delay):
                intentTimer.schedule(after: delay) { @MainActor [weak self] in self?.deadline(token) }
            case .cancelTimer:
                intentTimer.cancel()
            case .show(let id):
                hide()
                guard let tracker = candidate, ObjectIdentifier(tracker) == id else {
                    _ = intent.dismiss()
                    continue
                }
                current = tracker
                watch()
                show()
                // Its view left its window or lost its text while it waited: nothing shows, so the
                // intent must not think one does (the next would skip its delay).
                if shown == nil { _ = intent.dismiss() }
            case .hide:
                hide()
            }
        }
    }

    private func deadline(_ token: Int) {
        run(intent.deadline(token))
        if inside.isEmpty, shown == nil, !scrolling, !intent.isWarm { unwatch() }
    }

    /// Shows `current`, in one frame, below its view, or at `placed` (the anchor it was shown at) when it
    /// shows again with new text.
    private func show(at placed: NSRect? = nil) {
        guard let tracker = current, let view = tracker.view, let window = view.window, !Self.isClear(view),
              let text = tracker.text, let anchor = placed ?? tracker.screenRect else { return }
        let center = NSPoint(x: anchor.midX, y: anchor.midY)
        let screen = NSScreen.screens.first { $0.frame.contains(center) } ?? window.screen ?? NSScreen.main
        let shortcut = tracker.shortcut
        panel.show(text: text, shortcut: shortcut, scope: view.themeScope.fullStrength,
                   appearance: view.effectiveAppearance)
        // The surface sits `margin` inside the window (room for its shadow): place the surface.
        let origin = Self.origin(for: panel.surfaceSize, below: anchor, on: screen?.visibleFrame ?? anchor.insetBy(dx: -1000, dy: -1000))
        panel.setFrameOrigin(NSPoint(x: origin.x - TooltipPanel.margin, y: origin.y - TooltipPanel.margin))
        external = nil
        panel.present()
        shown = (text, shortcut)
        placedAnchor = anchor
        scheduleCheck()
    }

    /// Hides what shows, in one frame (the pointer left, a click, a key, a scroll, the app going inactive).
    private func hide(immediately: Bool = false) {
        checker.cancel()
        if shown != nil || immediately, external == nil, panel.isVisible { panel.hideNow() }
        shown = nil
        placedAnchor = nil
        current = nil
        if inside.isEmpty, !scrolling, candidate == nil, !intent.isWarm { unwatch() }
    }

    /// The page tooltip on screen (``showExternal(text:shortcut:anchor:preferAbove:in:)``): the page owns
    /// its hover intent and its hide; nil while a view's tooltip (or none) shows.
    private(set) var external: (text: String, shortcut: String?)?

    /// Shows a page's tooltip that has no room in its web view (``WebPopupHost``): the same panel,
    /// look and placement as a view's tooltip, at `anchor` (screen), below it unless `preferAbove`,
    /// flipping at the screen's edge. The page already waited its hover delay, so it shows at once.
    /// Returns the surface's frame (screen) and whether it sits below the anchor; nil when nothing shows.
    @discardableResult
    public func showExternal(text: String, shortcut: String?, anchor: NSRect, preferAbove: Bool = false,
                             in view: NSView) -> (frame: NSRect, below: Bool)? {
        guard !text.isEmpty, let window = view.window else { return nil }
        hide(immediately: true)
        let center = NSPoint(x: anchor.midX, y: anchor.midY)
        let screen = NSScreen.screens.first { $0.frame.contains(center) } ?? window.screen ?? NSScreen.main
        panel.show(text: text, shortcut: shortcut, scope: view.themeScope.fullStrength, appearance: view.effectiveAppearance)
        let bounds = screen?.visibleFrame ?? anchor.insetBy(dx: -1000, dy: -1000)
        let origin = Self.origin(for: panel.surfaceSize, below: anchor, on: bounds, preferAbove: preferAbove)
        panel.setFrameOrigin(NSPoint(x: origin.x - TooltipPanel.margin, y: origin.y - TooltipPanel.margin))
        panel.present()
        external = (text, shortcut)
        return (NSRect(origin: origin, size: panel.surfaceSize), origin.y < anchor.minY)
    }

    /// Takes a page's tooltip away (its pointer left, or the page hid it); a view's tooltip stays.
    public func hideExternal() {
        guard external != nil else { return }
        external = nil
        if shown == nil { panel.hideNow() }
    }

    /// While a tooltip shows: its view still in a visible window, not hidden, the app active and the
    /// pointer over it; else it goes, as if the pointer left.
    private func scheduleCheck() {
        checker.schedule(after: Self.recheck) { @MainActor [weak self] in
            guard let self, let tracker = current, shown != nil else { return }
            if Self.stillShows(tracker) { scheduleCheck() } else { exit(tracker) }
        }
    }

    /// The trackers whose view (or region) is under the pointer, or all of them when none is (the
    /// pointer unknown, or a view that moved since its area was entered).
    static func underPointer(_ trackers: [TooltipTracker]) -> [TooltipTracker] {
        let under = trackers.filter { tracker in
            guard let window = tracker.view?.window, let anchor = tracker.screenRect,
                  let pointer = PointerHover.pointer(in: window) else { return false }
            return anchor.insetBy(dx: -1, dy: -1).contains(window.convertPoint(toScreen: pointer))
        }
        return under.isEmpty ? trackers : under
    }

    /// The deepest tooltip under the pointer whose view draws; nil when its control shows its own text. A clear
    /// view's area takes no part (`isClear`): a hover control cleared by paint over a row must not hide the row's own
    /// tooltip under it, as a hidden one did not.
    static func pick(_ trackers: [TooltipTracker]) -> TooltipTracker? {
        let drawn = trackers.filter { $0.view.map { !isClear($0) } ?? false }
        return underPointer(drawn).max { $0.depth < $1.depth }.flatMap { $0.showsOwnText ? nil : $0 }
    }

    /// The view or an ancestor draws nothing (opacity 0): a hover control cleared by paint (the sidebar row's x and ⋮,
    /// HOVER COMMIT) keeps its tracking area, but shows no tooltip while it is clear, as a hidden one showed none.
    static func isClear(_ view: NSView) -> Bool {
        var next: NSView? = view
        while let current = next {
            if current.alphaValue == 0 { return true }
            next = current.superview
        }
        return false
    }

    static func stillShows(_ tracker: TooltipTracker) -> Bool {
        guard let view = tracker.view, let window = view.window, window.isVisible, !view.isHiddenOrHasHiddenAncestor, !isClear(view),
              WindowPlacement.noActivate || NSApp.isActive, let anchor = tracker.screenRect,
              let pointer = PointerHover.pointer(in: window) else { return false }
        // `PointerHover`: the real pointer, or DEBUG's synthesized one (a recording on a headless host).
        return anchor.insetBy(dx: -1, dy: -1).contains(window.convertPoint(toScreen: pointer))
    }

    /// Below the view and centered (above it when `preferAbove` and there is room), above it when
    /// there is no room below, shifted to stay on screen (screen coordinates: y grows upward).
    static func origin(for size: NSSize, below anchor: NSRect, on screen: NSRect, preferAbove: Bool = false) -> NSPoint {
        let below = anchor.minY - gap - size.height
        let above = anchor.maxY + gap
        let fitsBelow = below >= screen.minY + edge
        let fitsAbove = above + size.height <= screen.maxY - edge
        let y = preferAbove && fitsAbove ? above
            : fitsBelow ? below : min(above, screen.maxY - edge - size.height)
        let centered = anchor.midX - size.width / 2
        let x = min(max(screen.minX + edge, centered), max(screen.minX + edge, screen.maxX - edge - size.width))
        return NSPoint(x: x.rounded(), y: y.rounded())
    }

    private func watch() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel, .appKitDefined]
        ) { [weak self] event in
            if event.type == .scrollWheel {
                self?.scrolled()
            } else if event.type != .appKitDefined || event.subtype == .applicationDeactivated {
                self?.dismiss()
            }
            return event
        }
    }

    private func unwatch() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}
