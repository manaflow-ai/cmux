import AppKit

/// Where the palette opens and how much room it has: over its anchor view (a pane that asked for a page,
/// ``PaletteController/show(page:relativeTo:anchor:)``), else the parent window. An anchored card fits its pane
/// (``PaletteLayout/fit(anchor:)``). Leo, 2026-12-10, of the wallpaper folder picker that opened at the command
/// palette's full size over a Settings pane: "it just ates the whole thing."
@MainActor
struct PalettePlacement {
    /// The view the palette opens over, while it is shown; nil: the parent window.
    weak var anchor: NSView?

    /// The most room the card may take over `parent`: within the anchor's pane, nil without one.
    func limit(in parent: NSWindow?) -> CGSize? { rect(in: parent).map { PaletteLayout.fit(anchor: $0.size) } }

    /// Centered over the anchor view (``PaletteController/show(page:relativeTo:anchor:)``) or else the parent window, the card's top where
    /// Yab's field puts it (``PaletteLayout/cardTop(in:card:)``), clamped to the visible screen.
    func frame(for parent: NSWindow?, size: CGSize) -> NSRect {
        let screen = parent?.screen ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(origin: .zero, size: size)
        let area = rect(in: parent) ?? parent?.frame ?? visible
        let top = PaletteLayout.cardTop(in: area.height, card: size.height - 2 * PaletteLayout.shadowMargin)
        var origin = NSPoint(x: area.midX - size.width / 2, y: area.maxY - top - size.height + PaletteLayout.shadowMargin)
        origin.x = min(max(origin.x, visible.minX), visible.maxX - size.width)
        origin.y = min(max(origin.y, visible.minY), visible.maxY - size.height)
        return NSRect(origin: origin, size: size)
    }

    /// The anchor view's frame on screen while it is shown in `parent`, else nil.
    func rect(in parent: NSWindow?) -> NSRect? {
        guard let view = anchor, let window = view.window, window === parent, !view.isHiddenOrHasHiddenAncestor,
              view.bounds.width > 0, view.bounds.height > 0 else { return nil }
        return window.convertToScreen(view.convert(view.bounds, to: nil))
    }
}
