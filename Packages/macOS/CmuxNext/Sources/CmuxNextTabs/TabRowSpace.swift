public import AppKit
public import CmuxNextDesign

/// A pane's tab row outside its strip, on space that is the row's own: the pane itself past the strip (room the row
/// keeps for buttons that do not show now), or the empty space of a toolbar that lies under the row
/// (``PaneTabRowSpace``: the compact address bar layout puts its field and buttons there). The row is one bar, so
/// that space acts as the strip's own empty space does.
@MainActor public struct TabRowSpace {
    let strip: TabStripView
    let pane: NSView

    /// The row of `pane`, which holds `strip` as its subview.
    public init(strip: TabStripView, pane: NSView) { (self.strip, self.pane) = (strip, pane) }

    /// A press there. While the strip is the titlebar that is empty strip space, so the press moves the window, as in
    /// Chromium. Option-drag drags the pane from the strip (PaneSwapDrag), so it never moves the window here.
    public func press(atWindowPoint windowPoint: CGPoint) -> TitlebarPress {
        guard strip.actsAsTitlebar, NSApp.currentEvent?.modifierFlags.contains(.option) != true else { return .staysPut }
        return contains(windowPoint: windowPoint) ? .movesWindow : .staysPut
    }

    /// The tab bar's menu for a right click there: the space between + and a page's buttons opened nothing (Lucas
    /// 2026-12-04: "a dead zone for my right clicks"). Nil for any other click.
    public func menu(for event: NSEvent) -> NSMenu? {
        guard contains(windowPoint: event.locationInWindow), let menu = strip.contextMenuProvider?(.emptyStrip) else { return nil }
        strip.hoverCards.dismiss(.action)
        strip.menuTracking.begin(menu)
        return menu.withoutSystemItems()
    }

    /// Whether `windowPoint` lies on that space. A hidden strip has none, and neither has one that a band holds
    /// outside the pane (its frame is not in the pane's coordinates).
    func contains(windowPoint: CGPoint) -> Bool {
        guard !strip.isHidden, strip.superview === pane, let container = pane.superview else { return false }
        let (point, frame) = (pane.convert(windowPoint, from: nil), strip.frame)
        guard point.y >= frame.minY, point.y < frame.maxY, !frame.contains(point),
              let hit = pane.hitTest(container.convert(windowPoint, from: nil)) else { return false }
        return hit is any PaneTabRowSpace || (hit === pane && point.x >= frame.maxX)
    }
}
